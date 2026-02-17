############################################
# Foundation (Network + SAs + PubSub)
############################################

resource "google_compute_network" "vpc_network" {
  name                            = var.vpc_name
  auto_create_subnetworks         = false
  routing_mode                    = var.routing_mode
  delete_default_routes_on_create = true
}

resource "google_compute_subnetwork" "webapp_subnet" {
  name                     = var.webapp_subnet_name
  ip_cidr_range            = var.webapp_subnet_cidr
  region                   = var.region
  network                  = google_compute_network.vpc_network.self_link
  private_ip_google_access = true
}

resource "google_compute_subnetwork" "db_subnet" {
  name                     = var.db_subnet_name
  ip_cidr_range            = var.db_subnet_cidr
  region                   = var.region
  network                  = google_compute_network.vpc_network.self_link
  private_ip_google_access = true
}

resource "google_compute_route" "webapp_route" {
  name             = "${var.webapp_subnet_name}-internet-route"
  network          = google_compute_network.vpc_network.self_link
  dest_range       = "0.0.0.0/0"
  next_hop_gateway = "default-internet-gateway"
}

# Service Account for VM (runtime identity)
resource "google_service_account" "webapp_service_account" {
  account_id   = var.service_account_id
  display_name = var.service_account_display_name
}

# IAM roles (keep minimal for Step 1)
# NOTE: Use logWriter/metricWriter instead of logging.admin in most setups.
resource "google_project_iam_member" "runtime_logging" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.webapp_service_account.email}"
}

resource "google_project_iam_member" "runtime_metrics" {
  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.webapp_service_account.email}"
}

# Your app publishes to Pub/Sub topic (email verification)
resource "google_project_iam_member" "runtime_pubsub_publisher" {
  project = var.project_id
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:${google_service_account.webapp_service_account.email}"
}

# Pub/Sub Topic
resource "google_pubsub_topic" "verify_email_topic" {
  name    = var.pubsub_topic_name
  project = var.project_id
}

# Publisher SA (if you still want a separate identity for publishing)
resource "google_service_account" "publisher_service_account" {
  account_id   = "publisher-service-account"
  display_name = "Publisher Service Account"
  project      = var.project_id
}

resource "google_project_iam_member" "pubsub_publisher_iam" {
  project = var.project_id
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:${google_service_account.publisher_service_account.email}"
}

############################################
#  Private Service Access (Cloud SQL)
############################################

# Enable Service Networking API (needed for private services peering)
resource "google_project_service" "service_networking" {
  project            = var.project_id
  service            = "servicenetworking.googleapis.com"
  disable_on_destroy = false
}

# Reserve IP range used by Google-managed services (Cloud SQL private IP)
resource "google_compute_global_address" "private_services_access" {
  name          = "cloudsql-private-services-access"
  project       = var.project_id
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 24
  network       = google_compute_network.vpc_network.id
}

# Create the peering connection between your VPC and Google services
resource "google_service_networking_connection" "private_vpc_connection" {
  network                 = google_compute_network.vpc_network.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_services_access.name]

  depends_on = [google_project_service.service_networking]
}

############################################
#  KMS (CMEK) + IAM bindings
############################################

# Enable KMS API
resource "google_project_service" "cloudkms" {
  project            = var.project_id
  service            = "cloudkms.googleapis.com"
  disable_on_destroy = false
}

#Key ring
resource "google_kms_key_ring" "new_key_ring" {
  name     = var.ring_name
  project  = var.project_id
  location = var.region
}


# CMEK keys
resource "google_kms_crypto_key" "vm_cmek" {
  name            = "vm-cmek_v2"
  key_ring        = google_kms_key_ring.new_key_ring.id
  rotation_period = var.rotation_period
}

resource "google_kms_crypto_key" "sql_cmek" {
  name            = "sql-cmek_v2"
  key_ring        = google_kms_key_ring.new_key_ring.id
  rotation_period = var.rotation_period
}

resource "google_kms_crypto_key" "bucket_cmek" {
  name            = "bucket-cmek_v2"
  key_ring        = google_kms_key_ring.new_key_ring.id
  rotation_period = var.rotation_period
}

# Google-managed service accounts that must be allowed to use the keys
data "google_storage_project_service_account" "storage_account" {
  project = var.project_id
}

# Creates a Google-managed identity for Cloud SQL in your project (needed for CMEK)
resource "google_project_service_identity" "cloudsql_account" {
  provider = google-beta
  project  = var.project_id
  service  = "sqladmin.googleapis.com"
}

# Allow these identities to encrypt/decrypt with CMEK keys
resource "google_kms_crypto_key_iam_binding" "vm_binding" {
  crypto_key_id = google_kms_crypto_key.vm_cmek.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  members = [
    "serviceAccount:${google_service_account.webapp_service_account.email}",
    "serviceAccount:${data.google_storage_project_service_account.storage_account.email_address}",
    "serviceAccount:${google_project_service_identity.cloudsql_account.email}",
    "serviceAccount:service-${data.google_project.project.number}@compute-system.iam.gserviceaccount.com",
  ]
}

data "google_project" "project" {
  project_id = var.project_id
}

resource "google_kms_crypto_key_iam_binding" "sql_binding" {
  crypto_key_id = google_kms_crypto_key.sql_cmek.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  members = [
    "serviceAccount:${google_service_account.webapp_service_account.email}",
    "serviceAccount:${data.google_storage_project_service_account.storage_account.email_address}",
    "serviceAccount:${google_project_service_identity.cloudsql_account.email}",
  ]
}

resource "google_kms_crypto_key_iam_binding" "bucket_binding" {
  crypto_key_id = google_kms_crypto_key.bucket_cmek.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  members = [
    "serviceAccount:${google_service_account.webapp_service_account.email}",
    "serviceAccount:${data.google_storage_project_service_account.storage_account.email_address}",
    "serviceAccount:${google_project_service_identity.cloudsql_account.email}",
  ]
}



############################################
#  Cloud SQL + DB + User
############################################

resource "google_sql_database_instance" "cloudsql_instance_mysql" {
  name                = var.cloudsql_instance_name
  project             = var.project_id
  region              = var.region
  database_version    = var.cloudsql_database_version
  deletion_protection = false

  encryption_key_name = google_kms_crypto_key.sql_cmek.id

  settings {
    tier              = var.cloudsql_tier
    availability_type = var.cloudsql_availability_type
    disk_type         = var.cloudsql_disk_type
    disk_size         = var.cloudsql_disk_size

    backup_configuration {
      enabled            = true
      binary_log_enabled = true
    }

    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.vpc_network.self_link
    }
  }

  depends_on = [
    google_service_networking_connection.private_vpc_connection,
    google_kms_crypto_key_iam_binding.sql_binding
  ]
}

resource "google_sql_database" "webapp_database_mysql" {
  name     = var.webapp_database_name
  instance = google_sql_database_instance.cloudsql_instance_mysql.name
  project  = var.project_id
}

resource "random_password" "webapp_user_password" {
  length  = 16
  special = false
}

resource "google_sql_user" "webapp_user_mysql" {
  name     = var.webapp_user_name
  instance = google_sql_database_instance.cloudsql_instance_mysql.name
  project  = var.project_id
  password = random_password.webapp_user_password.result
}

############################################
#  Secure bucket + creds.json object
############################################

resource "google_service_account_key" "publisher_service_account_key" {
  service_account_id = google_service_account.publisher_service_account.name
  private_key_type   = "TYPE_GOOGLE_CREDENTIALS_FILE"
}

resource "google_storage_bucket" "secure_bucket" {
  name                        = "secure-bucket-for-creds"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true

  encryption {
    default_kms_key_name = google_kms_crypto_key.bucket_cmek.id
  }

  depends_on = [google_kms_crypto_key_iam_binding.bucket_binding]
}

resource "google_storage_bucket_object" "creds_file" {
  name   = "creds.json"
  bucket = google_storage_bucket.secure_bucket.name

  # Uses the publisher SA key you already create below
  content = base64decode(google_service_account_key.publisher_service_account_key.private_key)

  depends_on = [google_storage_bucket.secure_bucket]
}

resource "google_project_iam_member" "storage_viewer" {
  project = var.project_id
  role    = "roles/storage.objectViewer"
  member  = "serviceAccount:${google_service_account.webapp_service_account.email}"
}

resource "google_project_service" "compute" {
  project            = var.project_id
  service            = "compute.googleapis.com"
  disable_on_destroy = false
}

data "google_compute_image" "latest_custom_image" {
  family  = var.image_family
  project = var.custom_image_project_id
}

resource "google_compute_region_instance_template" "webapp_vm_template" {
  name_prefix  = "webapp-vm-template-"
  project      = var.project_id
  machine_type = var.machine_type
  region       = var.region

  disk {
    source_image = data.google_compute_image.latest_custom_image.self_link
    auto_delete  = true
    boot         = true
    disk_type    = "pd-balanced"
    disk_size_gb = var.disk

    disk_encryption_key {
      kms_key_self_link = google_kms_crypto_key.vm_cmek.id
    }
    source_image_encryption_key {
      kms_key_self_link = google_kms_crypto_key.vm_cmek.id
    }
  }

  network_interface {
    network    = google_compute_network.vpc_network.self_link
    subnetwork = google_compute_subnetwork.webapp_subnet.self_link

    access_config {} # ephemeral public IP for debugging
  }

  metadata = {
    startup-script = <<-EOT
        #!/bin/bash
    set -e

    # Path to the environment file
    ENV_PATH="/opt/webapp/.env"

    # Check if the .env file already exists
    if [ ! -f "$ENV_PATH" ]; then
      # Ensure the /opt/webapp directory exists
      mkdir -p /opt/webapp

      sudo gsutil cp gs://${google_storage_bucket.secure_bucket.name}/creds.json /opt/webapp/creds.json

      # Write environment variables to /opt/webapp/.env
      echo "DB_USERNAME=${google_sql_user.webapp_user_mysql.name}" >> $ENV_PATH
      echo "DB_PASSWORD=${random_password.webapp_user_password.result}" >> $ENV_PATH
      echo "DB_HOSTNAME=${google_sql_database_instance.cloudsql_instance_mysql.private_ip_address}" >> $ENV_PATH
      echo "DB_NAME=${google_sql_database.webapp_database_mysql.name}" >> $ENV_PATH
      echo "LOGFILE_PATH=/var/logs/webapp" >> $ENV_PATH
      echo "GCP_PROJECTID=${var.project_id}" >> $ENV_PATH
      echo "TOPIC_NAME=${google_pubsub_topic.verify_email_topic.name}" >> $ENV_PATH
      echo "CREDS_JSON=/opt/webapp/creds.json" >> $ENV_PATH
      sudo chown identityhub:identityhub $ENV_PATH
      sudo chown identityhub:identityhub /opt/webapp/creds.json
      # Debug: Echo a message to the instance's serial console log
      echo "Startup script has executed."
    else
      echo ".env file already exists, skipping environment setup."
    fi

    EOT
  }

  service_account {
    email  = google_service_account.webapp_service_account.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  tags = ["allow-ssh-traffic", "allow-app-traffic"]

  depends_on = [
    google_project_service.compute,
    google_project_iam_member.storage_viewer
  ]
}

resource "google_compute_firewall" "allow_ssh_traffic" {
  name    = "allow-ssh-traffic"
  project = var.project_id
  network = google_compute_network.vpc_network.self_link

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = ["0.0.0.0/0"] # later we'll lock this down
  target_tags   = ["allow-ssh-traffic"]
  priority      = 900
  direction     = "INGRESS"
}

resource "google_compute_firewall" "allow_app_traffic" {
  name    = "allow-app-traffic"
  project = var.project_id
  network = google_compute_network.vpc_network.self_link

  allow {
    protocol = "tcp"
    ports    = ["8080"]
  }

  source_ranges = ["0.0.0.0/0"] # later we'll restrict to LB ranges
  target_tags   = ["allow-app-traffic"]
  priority      = 910
  direction     = "INGRESS"
}


resource "google_compute_region_health_check" "webapp_health_check" {
  name    = "webapp-health-check"
  project = var.project_id
  region  = var.region

  check_interval_sec  = 30
  timeout_sec         = 10
  healthy_threshold   = 2
  unhealthy_threshold = 10

  http_health_check {
    port         = 8080
    request_path = "/healthz"
  }
}


resource "google_compute_region_instance_group_manager" "webapp_regional_manager" {
  name               = "webapp-regional-igm"
  project            = var.project_id
  region             = var.region
  base_instance_name = "webapp-vm"

  version {
    instance_template = google_compute_region_instance_template.webapp_vm_template.self_link
  }

  named_port {
    name = "http"
    port = 8080
  }

  auto_healing_policies {
    health_check      = google_compute_region_health_check.webapp_health_check.self_link
    initial_delay_sec = 300
  }

  # pick 2 zones inside your region
  distribution_policy_zones = [
    "${var.region}-a",
    "${var.region}-b"
  ]
}


resource "google_compute_region_autoscaler" "webapp_regional_autoscaler" {
  name    = "webapp-regional-autoscaler"
  project = var.project_id
  region  = var.region
  target  = google_compute_region_instance_group_manager.webapp_regional_manager.id

  autoscaling_policy {
    min_replicas    = var.min_replicas
    max_replicas    = var.max_replicas
    cooldown_period = 60

    cpu_utilization {
      target = var.cpu_utilization_target
    }
  }
}


resource "google_compute_firewall" "allow_lb_to_app" {
  name      = "allow-lb-to-webapp-8080"
  project   = var.project_id
  network   = google_compute_network.vpc_network.self_link
  direction = "INGRESS"
  priority  = 900

  allow {
    protocol = "tcp"
    ports    = ["8080"]
  }

  # Google LB + Health check ranges
  source_ranges = [
    "35.191.0.0/16",
    "130.211.0.0/22"
  ]

  target_tags = ["webapp"]
}


# ###########################################
#  HTTPS Load Balancer (NO DNS yet)
# ###########################################

module "gce-lb-https" {
  source  = "terraform-google-modules/lb-http/google"
  version = "~> 12.0"

  name    = "${var.network_prefix}-https-lb-v2"
  project = var.project_id

  # We’ll do HTTPS only
  ssl          = true
  http_forward = false

  # Google-managed SSL cert
  managed_ssl_certificate_domains = [var.domain_name]

  backends = {
    default = {
      description = "Webapp backend on port 8080"
      protocol    = "HTTP"

      port      = 8080
      port_name = "http" # MUST match MIG named_port name

      timeout_sec                     = 30
      connection_draining_timeout_sec = 300
      enable_cdn                      = false

      health_check = {
        check_interval_sec  = google_compute_region_health_check.webapp_health_check.check_interval_sec
        healthy_threshold   = google_compute_region_health_check.webapp_health_check.healthy_threshold
        timeout_sec         = google_compute_region_health_check.webapp_health_check.timeout_sec
        unhealthy_threshold = google_compute_region_health_check.webapp_health_check.unhealthy_threshold
        request_path        = google_compute_region_health_check.webapp_health_check.http_health_check[0].request_path
        port                = google_compute_region_health_check.webapp_health_check.http_health_check[0].port
      }

      log_config = {
        enable      = true
        sample_rate = 1.0
      }

      iap_config = {
        enable = false
      }

      groups = [
        {
          group = google_compute_region_instance_group_manager.webapp_regional_manager.instance_group
        }
      ]
    }
  }

  # Auto-create firewall rules for LB health checks to your instances
  firewall_networks = [google_compute_network.vpc_network.name]
  firewall_projects = [var.project_id]
}


resource "google_dns_record_set" "a_record_webapp" {
  managed_zone = var.managed_zone
  project      = var.project_id

  name    = "mukulsai.com." # MUST match your zone
  type    = "A"
  ttl     = 300
  rrdatas = [module.gce-lb-https.external_ip]
}

resource "google_project_service" "cloudfunctions" {
  project            = var.project_id
  service            = "cloudfunctions.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "cloudbuild" {
  project            = var.project_id
  service            = "cloudbuild.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "artifactregistry" {
  project            = var.project_id
  service            = "artifactregistry.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "eventarc" {
  project            = var.project_id
  service            = "eventarc.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "run" {
  project            = var.project_id
  service            = "run.googleapis.com"
  disable_on_destroy = false
}


resource "google_project_service" "vpc_access" {
  service = "vpcaccess.googleapis.com"
}


resource "google_vpc_access_connector" "vpc_connector" {
  name          = "my-vpc-connector"
  project       = var.project_id
  region        = var.region
  network       = google_compute_network.vpc_network.name
  ip_cidr_range = var.vpc_connector_cidr_range

  min_throughput = 200
  max_throughput = 300

  depends_on = [google_project_service.vpc_access]
}

resource "google_storage_bucket_object" "cloud_zip" {
  name   = var.cloud_zip_name
  bucket = google_storage_bucket.secure_bucket.name
  source = var.cloud_zip_source
}

resource "google_service_account" "cloud_function_service_account" {
  account_id   = var.cf_service_account_id
  display_name = var.cf_service_account_display_name
}

resource "google_project_iam_member" "cloud_sql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.cloud_function_service_account.email}"
}


resource "google_cloudfunctions2_function" "my_cloud_function_gen2" {
  name        = "my-cloud-function"
  description = "Cloud Function with VPC Connector"
  project     = var.project_id

  build_config {
    entry_point = var.entry_point
    runtime     = var.runtime
    source {
      storage_source {
        bucket = google_storage_bucket.secure_bucket.name
        object = google_storage_bucket_object.cloud_zip.name
      }
    }
  }

  service_config {
    vpc_connector         = google_vpc_access_connector.vpc_connector.id
    service_account_email = google_service_account.cloud_function_service_account.email
    environment_variables = {
      DB_NAME         = google_sql_database.webapp_database_mysql.name
      DB_USER         = google_sql_user.webapp_user_mysql.name
      DB_PASS         = random_password.webapp_user_password.result
      DB_HOST         = google_sql_database_instance.cloudsql_instance_mysql.private_ip_address
      MAILGUN_API_KEY = var.mailgun_api_key
      DOMAIN_NAME     = var.domain_name
      EXPIRE_MIN      = var.expiring_time
      GCP_PROJECT_ID     = var.project_id
      VERTEX_AI_LOCATION = var.region
    }
  }

  event_trigger {
    event_type   = "google.cloud.pubsub.topic.v1.messagePublished"
    pubsub_topic = google_pubsub_topic.verify_email_topic.id
  }

  depends_on = [
    google_vpc_access_connector.vpc_connector,
    google_service_networking_connection.private_vpc_connection
  ]
  location = var.region
}

# Enable Vertex AI API
resource "google_project_service" "aiplatform" {
  project            = var.project_id
  service            = "aiplatform.googleapis.com"
  disable_on_destroy = false
}

# Allow VM service account to call Vertex AI
resource "google_project_iam_member" "runtime_vertex_ai" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.webapp_service_account.email}"
}

# Allow Cloud Function service account to call Vertex AI
resource "google_project_iam_member" "cf_vertex_ai" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.cloud_function_service_account.email}"
}

############################################
# AI-Powered Incident Detection
############################################

# Enable Cloud Scheduler API
resource "google_project_service" "cloudscheduler" {
  project            = var.project_id
  service            = "cloudscheduler.googleapis.com"
  disable_on_destroy = false
}

# IAM: Allow Cloud Function SA to read logs
resource "google_project_iam_member" "cf_logging_viewer" {
  project = var.project_id
  role    = "roles/logging.viewer"
  member  = "serviceAccount:${google_service_account.cloud_function_service_account.email}"
}

# Upload log analyzer zip to the secure bucket
resource "google_storage_bucket_object" "log_analyzer_zip" {
  name   = var.log_analyzer_zip_name
  bucket = google_storage_bucket.secure_bucket.name
  source = var.log_analyzer_zip_source
}

# Log Analyzer Cloud Function (Gen 2, HTTP-triggered)
resource "google_cloudfunctions2_function" "log_analyzer_function" {
  name        = "log-analyzer"
  description = "AI-powered log analysis and incident detection"
  project     = var.project_id
  location    = var.region

  build_config {
    entry_point = "analyze_logs"
    runtime     = var.runtime
    source {
      storage_source {
        bucket = google_storage_bucket.secure_bucket.name
        object = google_storage_bucket_object.log_analyzer_zip.name
      }
    }
  }

  service_config {
    vpc_connector                  = google_vpc_access_connector.vpc_connector.id
    service_account_email          = google_service_account.cloud_function_service_account.email
    timeout_seconds                = 120
    available_memory               = "512Mi"
    ingress_settings               = "ALLOW_ALL"

    environment_variables = {
      GCP_PROJECT_ID     = var.project_id
      VERTEX_AI_LOCATION = var.region
      MAILGUN_API_KEY    = var.mailgun_api_key
      DOMAIN_NAME        = var.domain_name
      ALERT_EMAIL        = var.alert_email
      LOOKBACK_MINUTES   = var.log_analyzer_lookback_minutes
    }
  }

  depends_on = [
    google_vpc_access_connector.vpc_connector,
    google_project_iam_member.cf_vertex_ai,
    google_project_iam_member.cf_logging_viewer
  ]
}

# Service account for Cloud Scheduler to invoke the function
resource "google_cloud_run_v2_service_iam_member" "log_analyzer_invoker" {
  project  = var.project_id
  location = var.region
  name     = google_cloudfunctions2_function.log_analyzer_function.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.cloud_function_service_account.email}"
}

# Cloud Scheduler job to trigger the log analyzer every 5 minutes
resource "google_cloud_scheduler_job" "log_analyzer_scheduler" {
  name        = "log-analyzer-trigger"
  description = "Triggers the AI log analyzer every 5 minutes"
  project     = var.project_id
  region      = var.region
  schedule    = var.log_analyzer_schedule

  http_target {
    uri         = google_cloudfunctions2_function.log_analyzer_function.url
    http_method = "POST"

    oidc_token {
      service_account_email = google_service_account.cloud_function_service_account.email
    }
  }

  depends_on = [
    google_project_service.cloudscheduler,
    google_cloudfunctions2_function.log_analyzer_function
  ]
}

