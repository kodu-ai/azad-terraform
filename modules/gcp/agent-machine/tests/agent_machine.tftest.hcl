mock_provider "google" {
  override_during = plan
  mock_data "google_compute_zones" {
    defaults = { names = ["us-central1-a"] }
  }
}
mock_provider "tls" {}

variables {
  project_id        = "customer-project"
  region            = "us-central1"
  name              = "azad-board-1a2b"
  machine_type      = "n2-custom-8-16384"
  network           = "projects/customer-project/global/networks/default"
  subnetwork        = "projects/customer-project/regions/us-central1/subnetworks/default"
  ssh_source_ranges = ["10.80.0.0/17"]
}

run "defaults_to_ecdsa_p384_and_hardened_kex" {
  command = plan
  assert {
    condition     = tls_private_key.client.algorithm == "ECDSA" && tls_private_key.client.ecdsa_curve == "P384"
    error_message = "New agent machines default to ECDSA P-384 client keys."
  }
  assert {
    condition     = tls_private_key.host.algorithm == "ECDSA" && tls_private_key.host.ecdsa_curve == "P384"
    error_message = "New agent machines default to ECDSA P-384 host keys."
  }
  assert {
    condition     = strcontains(google_compute_instance.agents.metadata["startup-script"], "host_key=\"/etc/ssh/ssh_host_ecdsa_key\"")
    error_message = "ECDSA host keys are installed at /etc/ssh/ssh_host_ecdsa_key."
  }
  assert {
    condition     = strcontains(google_compute_instance.agents.metadata["startup-script"], "KexAlgorithms -curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256")
    error_message = "The startup script removes classical 128-bit KEX algorithms."
  }
  assert {
    condition     = strcontains(google_compute_instance.agents.metadata["startup-script"], "if ! \"$sshd_bin\" -t; then")
    error_message = "The startup script guards KexAlgorithms with an sshd -t fallback."
  }
}

run "existing_installs_can_pin_ed25519" {
  command = plan
  variables {
    ssh_key_algorithm = "ED25519"
  }
  assert {
    condition     = tls_private_key.client.algorithm == "ED25519" && tls_private_key.host.algorithm == "ED25519"
    error_message = "Existing installs can pin ED25519 to avoid unscheduled host-key rotation."
  }
  assert {
    condition     = strcontains(google_compute_instance.agents.metadata["startup-script"], "host_key=\"/etc/ssh/ssh_host_ed25519_key\"")
    error_message = "ED25519 host keys are installed at /etc/ssh/ssh_host_ed25519_key."
  }
  assert {
    condition     = strcontains(google_compute_instance.agents.metadata["startup-script"], "KexAlgorithms -curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256")
    error_message = "Pinned ED25519 installs still harden KexAlgorithms."
  }
}

run "ecdsa_curve_can_be_selected" {
  command = plan
  variables {
    ssh_ecdsa_curve = "P521"
  }
  assert {
    condition     = tls_private_key.client.ecdsa_curve == "P521" && tls_private_key.host.ecdsa_curve == "P521"
    error_message = "ECDSA curve selection applies to both client and host keys."
  }
}

run "rejects_unsupported_ssh_key_algorithm" {
  command = plan
  variables {
    ssh_key_algorithm = "RSA"
  }
  expect_failures = [var.ssh_key_algorithm]
}

run "rejects_unsupported_ssh_ecdsa_curve" {
  command = plan
  variables {
    ssh_ecdsa_curve = "P224"
  }
  expect_failures = [var.ssh_ecdsa_curve]
}
