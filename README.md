# IdentityHub — Terraform Infrastructure

Infrastructure as Code for the IdentityHub platform on Google Cloud Platform.

## What This Provisions

A single `terraform apply` creates the entire infrastructure:

**Networking**
- Custom VPC with no default routes
- Webapp subnet (10.0.1.0/24) with Private Google Access
- DB subnet (10.0.2.0/24)
- Internet route
- Private Service Access for Cloud SQL VPC peering
- VPC Connector for Cloud Functions (10.169.53.0/28)
- 3 firewall rules (SSH, app traffic, LB-only traffic)

**Compute**
- Regional instance template (e2-standard-2, CMEK-encrypted boot disk)
- Regional Managed Instance Group across 2 zones (us-central1-a, us-central1-b)
- Autoscaler (3–6 instances, 5% CPU target)
- Regional health check (/healthz, port 8080)

**Load Balancer & DNS**
- HTTPS Load Balancer with Google-managed SSL certificate
- DNS A record pointing domain to LB external IP

**Database**
- Cloud SQL MySQL instance (private IP only, regional HA, CMEK-encrypted)
- Application database and user
- Auto-generated random password

**Security**
- KMS key ring with 3 CMEK keys (VM, SQL, Bucket) — 30-day rotation
- 3 service accounts (Webapp VM, Publisher, Cloud Function)
- IAM bindings with least-privilege roles
- CMEK IAM bindings for Google-managed service agents

**Serverless**
- Pub/Sub topic for user registration events
- Cloud Function (Gen 2) for email verification — Pub/Sub triggered
- Cloud Function (Gen 2) for log analysis — HTTP triggered
- Cloud Scheduler job (every 5 minutes) for log analyzer

**Storage**
- CMEK-encrypted GCS bucket for credentials and function source code

**APIs Enabled**
- Compute, Service Networking, Cloud KMS, Cloud Functions, Cloud Build, Artifact Registry, Eventarc, Cloud Run, VPC Access, Cloud Scheduler, Vertex AI

## File Structure

```
├── main.tf          # All resources
├── variables.tf     # Input variables with defaults
├── providers.tf     # Google and Google-beta provider config
└── version.tf       # Terraform and provider version constraints
```

## Prerequisites

- Terraform >= 1.5.0
- GCP project with billing enabled
- `gcloud` CLI authenticated
- Domain with Cloud DNS managed zone created
- Mailgun account with domain verified
- Packer-built image in `webapp-image-family`
- Cloud Function source zips (serverless.zip, log-analyzer.zip)

## Usage

```bash
# Initialize
terraform init

# Preview changes
terraform plan -var-file="terraform.tfvars"

# Apply
terraform apply -var-file="terraform.tfvars"

# Destroy
terraform destroy -var-file="terraform.tfvars"
```

## Required Variables

Create a `terraform.tfvars` file (gitignored):

```hcl
project_id         = "identityhub-487219"
region             = "us-central1"
zone               = "us-central1-a"
mailgun_api_key    = "your-mailgun-api-key"
domain_name        = "mukulsai.com"
cloud_zip_source   = "./serverless.zip"
```

## Key Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `project_id` | — | GCP project ID (required) |
| `region` | `us-central1` | GCP region |
| `vpc_name` | `identityhub-vpc` | VPC name |
| `webapp_subnet_cidr` | `10.0.1.0/24` | Webapp subnet CIDR |
| `db_subnet_cidr` | `10.0.2.0/24` | DB subnet CIDR |
| `cloudsql_tier` | `db-custom-1-3840` | Cloud SQL machine type |
| `cloudsql_disk_size` | `100` | Cloud SQL disk size (GB) |
| `machine_type` | `e2-standard-2` | VM machine type |
| `min_replicas` | `3` | Autoscaler min instances |
| `max_replicas` | `6` | Autoscaler max instances |
| `cpu_utilization_target` | `0.05` | Autoscaler CPU target |
| `rotation_period` | `2592000s` | CMEK key rotation (30 days) |
| `mailgun_api_key` | — | Mailgun API key (required) |
| `domain_name` | — | Domain name (required) |
| `runtime` | `python312` | Cloud Function runtime |
| `expiring_time` | `2` | Verification token expiry (minutes) |

## Outputs

```bash
# Get values for GitHub secrets
terraform output -raw db_password
terraform output -raw db_private_ip
terraform output -raw bucket_name
terraform output -raw service_account_email
```

These outputs feed into GitHub Actions secrets for the CI/CD pipeline.

## Service Accounts Created

| Account | Used By | Key Roles |
|---------|---------|-----------|
| `webapp-vm-service-account` | GCE instances | logging.logWriter, monitoring.metricWriter, pubsub.publisher, storage.objectViewer, aiplatform.user |
| `publisher-service-account` | Pub/Sub auth (key in GCS) | pubsub.publisher |
| `cloud-function-sa` | Both Cloud Functions | cloudsql.client, aiplatform.user, logging.viewer, run.invoker |

## Architecture

```
Users → DNS → HTTPS LB → Regional MIG (3-6 VMs)
                              ↓ (private IP)
                          Cloud SQL MySQL
                              ↓ (async)
                    VM → Pub/Sub → Cloud Function → Mailgun
                              ↓
                    Vertex AI (risk scoring + email gen)

Cloud Scheduler → Log Analyzer CF → Cloud Logging → Vertex AI → Alert Email
```

## Notes

- All sensitive values (DB password, SA keys) are auto-generated — no hardcoded secrets
- State file contains sensitive data — do not commit to git
- For team use, configure GCS backend with state locking
- `google-beta` provider is used for `google_project_service_identity` (Cloud SQL CMEK)
- Cloud Function source zips must be placed in the project directory before apply