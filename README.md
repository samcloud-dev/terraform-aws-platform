# terraform-aws-platform

Terraform, Ansible and GitHub Actions code for the small AWS platform (ca-central-1) that hosts **FreshTrack**, my household food-expiry tracker, on single-node k3s.

The platform is built from code, configured over AWS Systems Manager with **no SSH**, checked by CI that logs in to AWS with **OIDC** (no stored keys), and destroyed after every session, so it costs nothing while idle.

> FreshTrack's application code, Helm chart and Argo CD config live in a separate repo (`freshtrack`). This repo owns everything that touches AWS or the server itself.

---

## Architecture

```mermaid
flowchart LR
  laptop["My laptop<br/>Terraform · Ansible · kubectl"]
  gh["GitHub Actions<br/>fmt · validate · tflint · plan"]
  subgraph aws["AWS ca-central-1"]
    sts["STS + OIDC provider<br/>plan-only role"]
    state[("S3 state bucket<br/>versioned · encrypted · lockfile")]
    ssm["Systems Manager<br/>admin door, no SSH"]
    mail[("S3 Ansible transfer bucket")]
    subgraph vpc["VPC 10.0.0.0/16 (modules/vpc)"]
      sg["Security group<br/>80/443 from my /32 only"]
      ec2["EC2 + Elastic IP<br/>k3s · IMDSv2 · encrypted gp3"]
    end
  end
  laptop -- "terraform apply / destroy" --> state
  laptop -- "Ansible + kubectl tunnel" --> ssm --> ec2
  ssm -. files .- mail
  gh -- "OIDC token → 1-hour creds" --> sts --> state
  sg --> ec2
```

## Repository layout

| Path | What it is |
|---|---|
| `bootstrap/` | Separate Terraform project, **never destroyed**: S3 state bucket, GitHub OIDC provider, plan-only CI role |
| `backend.tf` | S3 backend with native locking (`use_lockfile`) |
| `main.tf`, `modules/vpc/` | VPC module: 2 public + 2 private subnets in 2 AZs, internet gateway, route tables |
| `ec2.tf`, `iam.tf` | EC2 host, Elastic IP, security group, SSM-only instance role |
| `ansible.tf` | S3 transfer bucket used by Ansible's `aws_ssm` connection |
| `variables.tf` | `instance_type`, `root_volume_size`, `allowed_ingress_cidr` (sensitive, no default) |
| `ansible/` | `ansible.cfg`, dynamic `aws_ec2` inventory, `k3s.yml`, `kubeconfig.yml` |
| `.github/workflows/terraform-ci.yml` | CI: checks job, then plan job via OIDC |
| `CLAUDE.md` | Platform contract and working rules |

## How to run it

Prerequisites: Terraform 1.16+, AWS CLI v2 with the Session Manager plugin, Ansible (with `amazon.aws` and `botocore[crt]`), kubectl.

```bash
# 0. Once only: the state bucket and CI identity
cd bootstrap && terraform init && terraform apply && cd ..

# 1. Log in (short-lived) and build the platform
aws login --remote
terraform init
terraform apply -var 'instance_type=m7i-flex.large'   # 8 GB for k3s

# 2. Install k3s with Ansible over SSM
export ANSIBLE_SSM_BUCKET=$(terraform output -raw ansible_bucket_name)
cd ansible
ansible freshtrack -m ping
ansible-playbook playbooks/k3s.yml
ansible-playbook playbooks/kubeconfig.yml && chmod 600 ~/.kube/freshtrack-k3s.yaml

# 3. kubectl from the laptop through an SSM tunnel (6443 stays closed)
aws ssm start-session --target "$(terraform -chdir=.. output -raw web_instance_id)" \
  --document-name AWS-StartPortForwardingSession \
  --parameters 'portNumber=6443,localPortNumber=6443' --region ca-central-1
# in a second terminal:
kubectl --kubeconfig ~/.kube/freshtrack-k3s.yaml get nodes

# 4. Tear down (bootstrap stays)
cd .. && terraform destroy
```

`allowed_ingress_cidr` comes from a git-ignored `terraform.tfvars` (your IP as `/32`). Never commit state, tfvars, kubeconfig or keys.

## CI pipeline

Every pull request into `main` runs:

1. **checks**: `terraform fmt -check -recursive` → `init -backend=false` → `validate` → `tflint --recursive`
2. **plan** (only if checks pass): GitHub requests an OIDC token, AWS STS swaps it for 1-hour credentials on `github-actions-terraform-plan`, then `terraform plan` runs against the real state

The plan role can read AWS and write only the state lock file. It cannot apply. Its trust policy accepts only pull requests from this repo, matched on GitHub's immutable owner and repo IDs. All actions are pinned to full commit SHAs, and a ruleset blocks merging a red PR.

Repository secrets: `AWS_PLAN_ROLE_ARN`, `TF_VAR_allowed_ingress_cidr`.

## Security at a glance

- No SSH and no port 22; admin access and Ansible go through Systems Manager
- 80/443 open to one `/32` until HTTPS and basic auth pass the go-live checklist
- Host IAM role: SSM only (Ansible uses pre-signed S3 links, tested)
- IMDSv2 required, hop limit 1; encrypted gp3 disk and buckets; HTTPS-only bucket policies
- CI with OIDC and a read-only role; no AWS keys in GitHub
- Every change: branch → PR → CI → SonarCloud → review → merge

---

# Study guide: FreshTrack on the Terraform AWS platform

One project, two parts. **Part A** is the application; **Part B** is the platform it runs on; **Part C** is how they meet. Each topic has a plain-words idea, where it lives, a check-yourself question and the official doc.

## Part A: FreshTrack, the application

| Topic | The idea in plain words | Where it lives | Check yourself | Docs |
|---|---|---|---|---|
| What FreshTrack does | Tracks food by best-before or expiry date and sends one morning email with what expires in the next 3 days. It organises reminders; it does not judge food safety | `freshtrack` repo | Why does v1 have no user accounts? | — |
| Components | `web` (Flask UI), `api` (Flask), `expiry-checker` (CronJob that sends the email), PostgreSQL | `freshtrack` repo | Which component talks to the database, and which only to the api? | [Flask](https://flask.palletsprojects.com/) |
| Containers | Each component ships as an image on Docker Hub, built and scanned by CI | `freshtrack` CI | What is the difference between an image and a container? | [Docker docs](https://docs.docker.com/get-started/) |
| Deployments + Services | A Deployment keeps N copies of a pod running; a Service gives them one stable address | Helm chart | What happens if a web pod crashes? | [Deployments](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/) |
| StatefulSet + PVC | Postgres needs a stable name and its own disk that survives restarts | Helm chart | Why not run Postgres as a Deployment? | [StatefulSets](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/) |
| CronJob | A pod that runs on a schedule and exits: the morning email | Helm chart | What does `schedule: "0 7 * * *"` mean? | [CronJob](https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/) |
| Helm | One package (chart) with values per environment instead of many loose YAML files | `freshtrack/helm` | What goes in `values.yaml` vs a template? | [Helm](https://helm.sh/docs/) |
| Argo CD (GitOps) | Git is the source of truth; Argo CD keeps the cluster matching it | Argo CD app | What does "out of sync" mean? | [Argo CD](https://argo-cd.readthedocs.io/) |
| Secrets | AWS Parameter Store holds the secrets (SecureString, encrypted with my own KMS key); External Secrets Operator copies them into Kubernetes using IRSA; Reloader restarts pods when they change. Secrets survive every `terraform destroy` | Terraform: KMS key + ESO role · values: `aws ssm put-parameter` · cluster: ESO | Why must a secret value never be written in a `.tf` file? | [ESO: Parameter Store](https://external-secrets.io/latest/provider/aws-parameter-store/) |
| Ingress, TLS, basic auth | Traefik routes traffic in; cert-manager gets HTTPS certificates; basic auth keeps strangers out | cluster | Why does HTTPS need a domain name? | [cert-manager](https://cert-manager.io/docs/) |
| NetworkPolicies | A firewall between pods: default deny, then allow only the needed paths | cluster | Which pods may reach Postgres? | [NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/) |
| IRSA (planned) | The expiry-checker gets its own short-lived AWS credentials to send email with SES, through an OIDC token | both repos | How is IRSA like the CI login in Part B? | [IAM OIDC](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_oidc.html) |

## Part B: the Terraform AWS platform

| Day | Topic | The idea in plain words | Where it lives | Check yourself | Docs |
|---|---|---|---|---|---|
| 1 | Terraform basics | Describe what should exist; Terraform works out how to get there. `init → fmt → validate → plan → apply` | root | What does `plan` compare? | [Terraform CLI](https://developer.hashicorp.com/terraform/cli) |
| 2–3 | VPC, subnets, routing | A private network; public subnets have a road (route) to the internet gateway, private ones don't | `modules/vpc` | Why does a private subnet need a NAT to reach the internet? | [Amazon VPC](https://docs.aws.amazon.com/vpc/latest/userguide/) |
| 4 | EC2 + security group | A server, and a door that lists who may knock | `ec2.tf` | Refused vs timeout: which one means the door blocked you? | [Security groups](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-security-groups.html) |
| 5 | Hardening | No SSH (SSM instead), IMDSv2, encrypted disk, least-privilege role | `iam.tf`, `ec2.tf` | Why does hop limit 1 matter for containers? | [Session Manager](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager.html) |
| 6 | Remote state + locking | The register of what Terraform built lives in S3, with a lock so two runs can't collide | `bootstrap/`, `backend.tf` | When is `force-unlock` never safe? | [S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3) |
| — | Modules | A kit with an order form (variables) and a delivery slip (outputs) | `modules/vpc` | Why does moving code into a module need `moved` blocks? | [Modules](https://developer.hashicorp.com/terraform/language/modules) |
| 7 | Sizing, locked door, Elastic IP | Instance type and disk as variables; 80/443 from one IP; a fixed address during a session | `variables.tf`, `ec2.tf` | Why is the domain, not the IP, the stable address? | [Elastic IPs](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/elastic-ip-addresses-eip.html) |
| 8 | Ansible over SSM | A repeatable recipe for the server, sent through Systems Manager with an S3 mailbox | `ansible/`, `ansible.tf` | What does `changed=0` on a second run prove? | [aws_ssm connection](https://docs.ansible.com/ansible/latest/collections/amazon/aws/aws_ssm_connection.html) |
| 9 | k3s + dynamic inventory | Ansible finds the server by tags and installs single-node Kubernetes | `ansible/playbooks/k3s.yml` | Why does `creates:` make the install idempotent? | [k3s](https://docs.k3s.io/) |
| 9b | kubectl through an SSM tunnel | Fetch the kubeconfig (mode 0600), tunnel local 6443 to the server; the API stays closed | `ansible/playbooks/kubeconfig.yml` | Why does `get nodes` fail with "refused" when the tunnel is closed? | [Port forwarding](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html#sessions-remote-port-forwarding) |
| 10 | CI with OIDC | A QC lab on every PR; GitHub swaps a signed token for 1-hour credentials on a plan-only role | `.github/workflows/`, `bootstrap/github_oidc.tf` | What would go wrong if the trust policy didn't check `sub`? | [GitHub OIDC in AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws) |

## Part C: where the two meet

| Question | Platform repo (this one) | FreshTrack repo |
|---|---|---|
| Who builds the server and network? | Terraform | — |
| Who installs k3s and Argo CD? | Ansible | — |
| Who decides what runs in the cluster? | — | Helm chart + Argo CD |
| Who opens the door at go-live? | Widen `allowed_ingress_cidr` | Go-live checklist (HTTPS + basic auth) |
| Who gives the expiry-checker AWS access? | IRSA AWS side: OIDC provider + SES role | Service account that uses the role |
| What happens at the end? | `terraform destroy` | `pg_dump` first |

**Rule of thumb:** touches AWS or the server → this repo. Runs inside Kubernetes → the FreshTrack repo.

## Interview stories

1. **CI without keys:** the first OIDC login was refused. CloudTrail showed GitHub's `sub` claim included immutable owner and repo IDs; my trust policy matched names only. I set the exact claim, so the policy got stricter, not looser.
2. **Least privilege, tested:** I tried Ansible over SSM with no S3 permission on the host first. It worked through pre-signed links, so the host role stayed SSM-only.
3. **State lock:** an interrupted run left a lock. I checked for running processes and the lock file before forcing anything; it had already been released.
4. **Valid isn't correct:** `versions.tf` was committed empty and `validate` passed. PR review caught it.

## Decisions

| Decision | Choice | Why |
|---|---|---|
| Server access | Systems Manager (`aws_ssm`), no SSH | No port 22, no keys, every session audited |
| Instance size | `t3.small` while learning, `m7i-flex.large` (8 GB) for k3s | Pay for the big server only when k3s needs it |
| Public address | Elastic IP inside the stack, domain as the stable name | Released on destroy, so no idle charge |
| CI login | GitHub OIDC → plan-only role | No AWS keys stored in GitHub; CI cannot apply |
| Secrets | **Parameter Store + KMS** (not OpenBao) | Secrets live outside the cluster and survive every `terraform destroy` |
| Budget | AWS Budget in `bootstrap/`, **$5/month** (a variable), `include_credit = false` | Watches real usage, not usage hidden by credits; raised before the trial week |
| Queues (SQS) | Not used here; saved for ClinicQ | One email a day does not need a queue |
| Still open | Domain name, AMI (Amazon Linux 2023 or Ubuntu LTS) | |

## Roadmap

| # | Stage | What gets built | Repo |
|---|---|---|---|
| ✅ | Days 1–10 | Network, host, hardening, remote state, modules, Ansible, k3s, kubectl tunnel, CI with OIDC | platform |
| 1 | Day 11: Budget | `bootstrap/budget.tf`: $5 limit, alerts at 50% and 80% actual, 100% forecast | platform |
| 2 | Helm chart | FreshTrack chart (web, api, expiry-checker, Postgres), tested on Minikube | freshtrack |
| 3 | Argo CD | Installed on k3s with Ansible; FreshTrack deployed privately (my IP only) | both |
| 4 | Identity foundation | IRSA on k3s: S3-hosted OIDC discovery docs, IAM OIDC provider, issuer flags via Ansible | platform |
| 5 | Secrets | KMS key + ESO role (read `/freshtrack/*`); values added once with `aws ssm put-parameter`; ESO + Reloader | both |
| 6 | Email | SES + a send-only role for the expiry-checker (IRSA) | both |
| 7 | Data + front door | Postgres with `pg_dump`, domain + DNS, cert-manager HTTPS, basic auth | both |
| 8 | Lock down | NetworkPolicies, default deny | freshtrack |
| 9 | Go-live → trial week | Raise the budget, widen `allowed_ingress_cidr`, one week of household use | both |
| 10 | Wrap-up | `pg_dump` → `terraform destroy` → write-up | both |
| Later | Guards + extras | Auto-stop Lambda (EventBridge Scheduler), log retention, alerts, Patch Manager, Infracost | platform |
