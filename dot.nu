#!/usr/bin/env nu

# Shoehorn demo: one UpCloud cluster for Shoehorn and Keycloak, three workload
# clusters (prod-eu, prod-us, staging) with Argo CD and the Shoehorn agent.

const shoehorn_version = "0.7.1"
const traefik_version = "43.0.0"
const cert_manager_version = "v1.21.3"
const argocd_version = "10.20.2"

const clusters = [
    {name: "shoehorn", zone: "de-fra1", cidr: "10.0.1.0/24", nodes: 3, plan: "4xCPU-8GB"}
    {name: "prod-eu", zone: "fi-hel1", cidr: "10.0.2.0/24", nodes: 2, plan: "2xCPU-4GB"}
    {name: "prod-us", zone: "us-nyc1", cidr: "10.0.3.0/24", nodes: 2, plan: "2xCPU-4GB"}
    {name: "staging", zone: "de-fra1", cidr: "10.0.4.0/24", nodes: 2, plan: "2xCPU-4GB"}
]

const workload_clusters = ["prod-eu", "prod-us", "staging"]

const services = ["payments-api", "ledger", "checkout-web", "notifications"]

const gitops_repo = "shoehorn-gitops"

def main [] {}

# Everything up to the first login: clusters, Keycloak, Shoehorn, Argo CD and the apps.
def --env "main setup" [] {

    rm --force .env

    let github_org = get-env GITHUB_ORG "GitHub organization for the demo repos"
    let app_id = get-env GITHUB_APP_ID "GitHub App ID"
    let key_path = get-env GITHUB_APP_PRIVATE_KEY_PATH "path to the GitHub App private key (.pem)"
    get-env UPCLOUD_TOKEN "UpCloud API token" --secret | ignore

    mkdir tmp

    create-service-repos $github_org

    create-gitops-repo $github_org

    print $"
Install the GitHub App in (ansi yellow_bold)($github_org)(ansi reset) on (ansi yellow_bold)Only select repositories(ansi reset): ($services | append $gitops_repo | str join ', ').
The installation ID is the number at the end of the URL of the installation's settings page.
"
    let installation_id = get-env GITHUB_INSTALLATION_ID "GitHub App installation ID"

    create-clusters

    let ip = install-ingress
    let shoehorn_host = $"shoehorn.($ip).nip.io"
    let keycloak_host = $"keycloak.($ip).nip.io"
    $"export SHOEHORN_HOST=($shoehorn_host)\n" | save --append .env
    $"export KEYCLOAK_HOST=($keycloak_host)\n" | save --append .env

    let secrets = {
        web_client: (openssl rand -hex 24)
        api_client: (openssl rand -hex 24)
        alice: (openssl rand -hex 12)
        bob: (openssl rand -hex 12)
    }
    $"export ALICE_PASSWORD=($secrets.alice)\n" | save --append .env
    $"export BOB_PASSWORD=($secrets.bob)\n" | save --append .env

    install-keycloak $keycloak_host $shoehorn_host $secrets

    (
        install-shoehorn $shoehorn_host $keycloak_host $secrets
            $app_id $installation_id $key_path
    )

    for cluster in $workload_clusters {
        install-argocd $cluster
    }

    print $"
Open (ansi yellow_bold)https://($shoehorn_host)(ansi reset) and sign in as (ansi yellow_bold)alice(ansi reset) with the password (ansi yellow_bold)($secrets.alice)(ansi reset).
Go to (ansi yellow_bold)Admin > API Keys(ansi reset), create a key with the (ansi yellow_bold)k8s-agents:create(ansi reset) scope, and run:

    (ansi yellow_bold)./dot.nu setup agents --api-key <the key>(ansi reset)
"

}

# Registers the three workload clusters in Shoehorn and installs the agent in each.
def --env "main setup agents" [
    --api-key: string  # Shoehorn API key with the k8s-agents:create scope
] {

    let shoehorn_host = $env.SHOEHORN_HOST

    for cluster in $workload_clusters {

        print $"Registering (ansi yellow_bold)($cluster)(ansi reset)..."

        let registration = (
            http post --content-type application/json
                --headers [Authorization $"Bearer ($api_key)"]
                $"https://($shoehorn_host)/api/v1/k8s/agents/register"
                {clusterId: $cluster, name: $cluster}
        )

        (
            helm upgrade --install shoehorn-k8s-agent
                oci://ghcr.io/shoehorn-dev/helm-charts/shoehorn-k8s-agent
                --version $shoehorn_version
                --kubeconfig $"kubeconfig-($cluster).yaml"
                --namespace shoehorn --create-namespace
                --values shoehorn/agent-values.yaml
                --set $"shoehorn.apiURL=https://($shoehorn_host)"
                --set $"shoehorn.apiToken=($registration.token)"
                --set $"shoehorn.cluster.id=($cluster)"
                --set $"shoehorn.cluster.name=($cluster)"
                --wait
        )

    }

    merge-kubeconfigs

}

# Breaks payments-api in prod-eu for ten minutes, then fixes it. Run it at least
# an hour before asking about it, so Kubernetes has forgotten the events.
def "main incident" [] {

    let dir = $"tmp/repos/($gitops_repo)"
    let file = $"($dir)/apps/payments-api/overlays/prod-eu/kustomization.yaml"

    open --raw $file
        | str replace "        value: 3" "        value: 3
      - op: replace
        path: /spec/template/spec/containers/0/args
        value: [\"--port\", \"not-a-port\"]"
        | save --force $file
    git -C $dir add .
    git -C $dir commit --quiet -m "payments-api: new listener config"
    git -C $dir push --quiet

    print $"payments-api in prod-eu is crashing. Waiting (ansi yellow_bold)10 minutes(ansi reset) before the fix..."
    sleep 10min

    git -C $dir revert --no-edit HEAD
    git -C $dir push --quiet

    print "Fixed. Ask about it in an hour or more."

}

# Scales ledger in staging by hand, so Argo CD reports it as out of sync.
def "main drift" [] {

    (
        kubectl --kubeconfig kubeconfig-staging.yaml --namespace payments
            scale deployment ledger --replicas 3
    )

}

# Deletes everything on UpCloud and the generated repos. The GitHub App stays.
def "main destroy" [] {

    destroy-upcloud

    for repo in ($services | append $gitops_repo) {
        gh repo delete $"($env.GITHUB_ORG)/($repo)" --yes
    }

}

def destroy-upcloud [] {

    # UpCloud's storage classes use the Retain policy, so volumes outlive the clusters.
    let volumes = ($clusters | each {|cluster|
        let kubeconfig = $"kubeconfig-($cluster.name).yaml"
        if ($kubeconfig | path exists) {
            kubectl --kubeconfig $kubeconfig get pv --output json
                | from json | get items | get spec.csi.volumeHandle
        } else { [] }
    } | flatten)

    let cluster_ids = (upctl kubernetes list --output json | from json
        | where name in ($clusters | get name) | get uuid)

    $clusters | par-each {|cluster|
        do --ignore-errors { upctl kubernetes delete $cluster.name }
    } | ignore

    print $"Waiting for the (ansi yellow_bold)clusters(ansi reset) to go away..."
    while ((upctl kubernetes list --output json | from json | where name in ($clusters | get name) | length) > 0) {
        sleep 30sec
    }

    # Load balancers created for LoadBalancer Services are named after the cluster UUID.
    let lbs = (upctl load-balancer list --output json | from json
        | where {|lb| $cluster_ids | any {|id| $lb.name | str starts-with $id } })
    for lb in $lbs {
        upctl load-balancer delete $lb.uuid
    }
    while ((upctl load-balancer list --output json | from json | where uuid in ($lbs | get uuid) | length) > 0) {
        sleep 15sec
    }

    for volume in $volumes {
        do --ignore-errors { upctl storage delete $volume }
    }

    $clusters | par-each {|cluster|
        do --ignore-errors { upctl network delete $cluster.name }
    } | ignore

    rm --force ...(glob kubeconfig-*.yaml)

}

def get-env [
    name: string
    description: string
    --secret
] {

    mut value = ""
    if $name in $env {
        $value = ($env | get $name)
    } else if $secret {
        $value = (input --suppress-output $"(ansi green_bold)Enter ($description): (ansi reset)")
        print ""
    } else {
        $value = (input $"(ansi green_bold)Enter ($description): (ansi reset)")
    }
    $"export ($name)=($value)\n" | save --append .env
    load-env {$name: $value}
    $value

}

def create-clusters [] {

    $clusters | par-each {|cluster|

        do --ignore-errors {(
            upctl network create --name $cluster.name --zone $cluster.zone
                --ip-network $"address=($cluster.cidr),dhcp=true"
        )}

        # Rerunning setup reuses clusters that already exist. UpCloud occasionally
        # refuses a create ("Cluster dependencies creation failed"), so retry.
        mut attempt = 1
        while (cluster-state $cluster.name) == "" and $attempt <= 3 {
            print $"Creating (ansi yellow_bold)($cluster.name)(ansi reset) in ($cluster.zone), attempt ($attempt)..."
            do --ignore-errors {(
                upctl kubernetes create --name $cluster.name --zone $cluster.zone
                    --network $cluster.name
                    --node-group $"count=($cluster.nodes),name=default,plan=($cluster.plan)"
                    --version "1.36"
                    --kubernetes-api-allow-ip "0.0.0.0/0"
            )}
            if (cluster-state $cluster.name) == "" { sleep 60sec }
            $attempt = $attempt + 1
        }

        while (cluster-state $cluster.name) != "running" { sleep 30sec }
        while (upctl kubernetes node-group show $cluster.name --name default --output json
            | from json | get state) != "running" { sleep 30sec }

        (
            upctl kubernetes config $cluster.name --output yaml
                --write $"kubeconfig-($cluster.name).yaml"
        )

    } | ignore

}

def cluster-state [name: string] {
    upctl kubernetes list --output json | from json
        | where name == $name | get --optional 0.state | default ""
}

def create-service-repos [github_org: string] {

    for service in $services {

        print $"Creating (ansi yellow_bold)($github_org)/($service)(ansi reset)..."

        do --ignore-errors { gh repo create $"($github_org)/($service)" --public }

        let dir = $"tmp/repos/($service)"
        rm --recursive --force $dir
        mkdir $dir
        ^cp -R $"repos/($service)/." $dir
        # Kept as `shoehorn/` in this repo so Shoehorn's crawler doesn't index the templates.
        mv $"($dir)/shoehorn" $"($dir)/.shoehorn"
        for file in (glob $"($dir)/**/*" --no-dir) {
            open --raw $file | str replace --all "GITHUB_ORG" $github_org | save --force $file
        }
        git -C $dir init --quiet --initial-branch main
        git -C $dir add .
        git -C $dir commit --quiet -m "Initial commit"
        git -C $dir push --quiet --force $"https://github.com/($github_org)/($service)" main

    }

}

def create-gitops-repo [github_org: string] {

    print $"Creating (ansi yellow_bold)($github_org)/($gitops_repo)(ansi reset)..."

    do --ignore-errors { gh repo create $"($github_org)/($gitops_repo)" --public }

    let dir = $"tmp/repos/($gitops_repo)"
    rm --recursive --force $dir
    mkdir $dir
    cp --recursive apps clusters $dir
    for file in (glob $"($dir)/**/*.yaml") {
        open --raw $file
            | str replace --all "GITHUB_ORG" $github_org
            | str replace --all "REPO_URL" $"https://github.com/($github_org)/($gitops_repo)"
            | save --force $file
    }
    git -C $dir init --quiet --initial-branch main
    git -C $dir add .
    git -C $dir commit --quiet -m "Initial commit"
    git -C $dir remote add origin $"https://github.com/($github_org)/($gitops_repo)"
    git -C $dir push --quiet --force --set-upstream origin main

}

def install-ingress [] {

    let kubeconfig = "kubeconfig-shoehorn.yaml"

    (
        helm upgrade --install traefik traefik
            --repo https://traefik.github.io/charts --version $traefik_version
            --kubeconfig $kubeconfig
            --values traefik/values.yaml
            --namespace traefik --create-namespace --wait
    )

    (
        helm upgrade --install cert-manager cert-manager
            --repo https://charts.jetstack.io --version $cert_manager_version
            --kubeconfig $kubeconfig
            --namespace cert-manager --create-namespace
            --set crds.enabled=true --wait
    )

    kubectl --kubeconfig $kubeconfig apply --filename shoehorn/cluster-issuer.yaml

    print $"Waiting for the (ansi yellow_bold)load balancer(ansi reset)..."

    mut lb_host = ""
    while $lb_host == "" {
        $lb_host = (
            kubectl --kubeconfig $kubeconfig --namespace traefik
                get service traefik
                --output jsonpath="{.status.loadBalancer.ingress[0].hostname}"
        )
        if $lb_host == "" { sleep 10sec }
    }

    # UpCloud load balancers come with a hostname, not an IP. nip.io needs the IP.
    mut ip = ""
    while $ip == "" {
        let answer = (
            http get --headers [accept application/dns-json]
                $"https://cloudflare-dns.com/dns-query?name=($lb_host)&type=A"
        ) | from json
        $ip = ($answer | get --optional Answer | default [] | where type == 1 | get --optional 0.data | default "")
        if $ip == "" { sleep 10sec }
    }

    $ip

}

def install-keycloak [
    keycloak_host: string
    shoehorn_host: string
    secrets: record
] {

    let kubeconfig = "kubeconfig-shoehorn.yaml"

    open --raw keycloak/realm.json
        | str replace --all "SHOEHORN_HOST" $shoehorn_host
        | str replace --all "WEB_CLIENT_SECRET" $secrets.web_client
        | str replace --all "API_CLIENT_SECRET" $secrets.api_client
        | str replace --all "ALICE_PASSWORD" $secrets.alice
        | str replace --all "BOB_PASSWORD" $secrets.bob
        | save --force tmp/realm.json

    open --raw keycloak/keycloak.yaml
        | str replace --all "KEYCLOAK_HOST" $keycloak_host
        | save --force tmp/keycloak.yaml

    kubectl --kubeconfig $kubeconfig create namespace keycloak --dry-run=client --output yaml
        | kubectl --kubeconfig $kubeconfig apply --filename -

    (
        kubectl --kubeconfig $kubeconfig --namespace keycloak
            create secret generic keycloak-realm
            --from-file=realm.json=tmp/realm.json
            --dry-run=client --output yaml
    ) | kubectl --kubeconfig $kubeconfig apply --filename -

    (
        kubectl --kubeconfig $kubeconfig --namespace keycloak
            create secret generic keycloak
            $"--from-literal=admin-password=(openssl rand -hex 12)"
            --dry-run=client --output yaml
    ) | kubectl --kubeconfig $kubeconfig apply --filename -

    kubectl --kubeconfig $kubeconfig apply --filename tmp/keycloak.yaml

    (
        kubectl --kubeconfig $kubeconfig --namespace keycloak
            rollout status deployment keycloak --timeout 10m
    )

    print $"Waiting for the (ansi yellow_bold)Keycloak certificate(ansi reset)..."

    (
        kubectl --kubeconfig $kubeconfig --namespace keycloak
            wait certificate keycloak-tls --for condition=Ready --timeout 10m
    )

}

def install-shoehorn [
    shoehorn_host: string
    keycloak_host: string
    secrets: record
    app_id: string
    installation_id: string
    key_path: string
] {

    let kubeconfig = "kubeconfig-shoehorn.yaml"

    kubectl --kubeconfig $kubeconfig create namespace shoehorn --dry-run=client --output yaml
        | kubectl --kubeconfig $kubeconfig apply --filename -

    (
        kubectl --kubeconfig $kubeconfig --namespace shoehorn
            create secret generic shoehorn-credentials
            $"--from-literal=postgres_password=(openssl rand -hex 24)"
            $"--from-literal=db_password=(openssl rand -hex 24)"
            $"--from-literal=valkey_password=(openssl rand -hex 24)"
            $"--from-literal=meilisearch_master_key=(openssl rand -hex 32)"
            $"--from-literal=jwt_secret=(openssl rand -hex 32)"
            $"--from-literal=auth_encryption_key=(openssl rand -base64 32)"
            $"--from-literal=secrets_encryption_key=(openssl rand -base64 32)"
            $"--from-literal=keycloak_client_secret=($secrets.web_client)"
            $"--from-literal=keycloak_admin_client_secret=($secrets.api_client)"
            $"--from-literal=upcloud_token=($env.UPCLOUD_TOKEN)"
            $"--from-file=github_app_private_key=($key_path)"
            --dry-run=client --output yaml
    ) | kubectl --kubeconfig $kubeconfig apply --filename -

    open --raw shoehorn/values.yaml
        | str replace --all "SHOEHORN_HOST" $shoehorn_host
        | str replace --all "KEYCLOAK_HOST" $keycloak_host
        | str replace --all "GITHUB_APP_ID" $app_id
        | str replace --all "GITHUB_INSTALLATION_ID" $installation_id
        | str replace --all "GITHUB_ORG_NAME" $env.GITHUB_ORG
        | save --force tmp/shoehorn-values.yaml

    (
        helm upgrade --install shoehorn
            oci://ghcr.io/shoehorn-dev/helm-charts/shoehorn
            --version $shoehorn_version
            --kubeconfig $kubeconfig
            --namespace shoehorn
            --values tmp/shoehorn-values.yaml
            --wait --timeout 20m
    )

    print $"Waiting for the (ansi yellow_bold)Shoehorn certificate(ansi reset)..."

    (
        kubectl --kubeconfig $kubeconfig --namespace shoehorn
            wait certificate shoehorn-tls --for condition=Ready --timeout 10m
    )

}

def install-argocd [cluster: string] {

    let kubeconfig = $"kubeconfig-($cluster).yaml"

    print $"Installing (ansi yellow_bold)Argo CD(ansi reset) in ($cluster)..."

    (
        helm upgrade --install argocd argo-cd
            --repo https://argoproj.github.io/argo-helm --version $argocd_version
            --kubeconfig $kubeconfig
            --namespace argocd --create-namespace --wait
    )

    open --raw argocd/root.yaml
        | str replace --all "REPO_URL" $"https://github.com/($env.GITHUB_ORG)/($gitops_repo)"
        | str replace --all "CLUSTER_NAME" $cluster
        | kubectl --kubeconfig $kubeconfig apply --filename -

}

# One kubeconfig with a context per workload cluster, for the agent that uses kubectl.
def --env merge-kubeconfigs [] {

    # UpCloud names every kubeconfig user `kubernetes-admin`. Merged as they are,
    # every context would end up with the first cluster's credentials.
    for cluster in $workload_clusters {
        let file = $"kubeconfig-($cluster).yaml"
        (
            yq --inplace
                $".users[0].name = \"($cluster)\" | .contexts[0].context.user = \"($cluster)\" | .contexts[0].name = \"($cluster)\" | .current-context = \"($cluster)\""
                $file
        )
    }

    let files = ($workload_clusters | each {|c| $"($env.PWD)/kubeconfig-($c).yaml" } | str join ":")
    with-env {KUBECONFIG: $files} {
        kubectl config view --flatten | save --force kubeconfig-workloads.yaml
    }

    $"export KUBECONFIG_WORKLOADS=($env.PWD)/kubeconfig-workloads.yaml\n" | save --append .env

}
