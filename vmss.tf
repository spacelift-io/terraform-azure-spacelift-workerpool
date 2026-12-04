locals {
  # Null-safe so a missing URL surfaces as the VMSS precondition error below
  # rather than a template interpolation error here.
  worker_comms_url = var.worker_comms_url == null ? "" : var.worker_comms_url
  worker_comms_configuration = join("\n", compact([
    "export SPACELIFT_WORKER_COMMS_PROTOCOL=\"${var.worker_comms_protocol}\"",
    var.worker_comms_protocol == "poll" ? "export SPACELIFT_WORKER_COMMS_URL=\"${local.worker_comms_url}\"" : null,
  ]))

  exit_command_map = {
    "Reboot" : { command : "reboot", message : "Rebooting in 15 seconds" },
    "Shutdown" : { command : "poweroff", message : "Powering off in 15 seconds" }
  }

  process_exit_command = var.process_exit_behavior == "None" ? "" : <<EOF
echo "${local.exit_command_map[var.process_exit_behavior].message}" >> /var/log/spacelift/error.log
sleep 15
${local.exit_command_map[var.process_exit_behavior].command}
  EOF

  systemd_stop_post = var.process_exit_behavior == "None" ? "" : "ExecStopPost=+/bin/sh -c 'sleep 15 && ${local.exit_command_map[var.process_exit_behavior].command}'"

  worker_script_head = <<EOF
#!/bin/bash
spacelift() {
set -e

# Ensure the Spacelift log directory exists in case it hasn't been provisioned on the VM image
mkdir -p /var/log/spacelift
  EOF

  worker_script_tail = <<EOF
currentArch=$(uname -m)

if [[ "$currentArch" != "x86_64" && "$currentArch" != "aarch64" ]]; then
  echo "Unsupported architecture: $currentArch" >> /var/log/spacelift/error.log
  return 1
fi

# Check if we're connecting to FedRAMP environment by decoding SPACELIFT_TOKEN
fedrampSuffix=""
if [[ -n "$SPACELIFT_TOKEN" ]]; then
  # Decode the base64 token and extract broker endpoint
  decoded_token=$(echo "$SPACELIFT_TOKEN" | base64 -d 2>/dev/null || echo "")
  if [[ -n "$decoded_token" ]]; then
    broker_endpoint=$(echo "$decoded_token" | jq -r '.broker.endpoint' 2>/dev/null || echo "")
    if [[ "$broker_endpoint" == *".fedramp.spacelift.io" ]] || [[ "$broker_endpoint" == *".fedramp.spacelift.dev" ]]; then
      fedrampSuffix="-fedramp"
    fi
  fi
fi

# Canonical names, used when the launcher manifest can't be used.
baseURL="https://downloads.${var.domain_name}/spacelift-launcher$fedrampSuffix"
binaryURL=$(printf "%s-%s" "$baseURL" "$currentArch")
shaSumURL=$(printf "%s-%s_%s" "$baseURL" "$currentArch" "SHA256SUMS")
shaSumSigURL=$(printf "%s-%s_%s" "$baseURL" "$currentArch" "SHA256SUMS.sig")

# The launcher manifest names the commit whose launcher to download, so the
# binary, checksum file and signature always come from the same build. Any
# manifest problem falls back to the canonical names and never stops the boot.
manifestURL="https://downloads.${var.domain_name}/launcher-manifest.json"
manifestPrefix="launcher$fedrampSuffix"
if [[ "$currentArch" == "aarch64" ]]; then
  manifestPrefix="$manifestPrefix-arm64"
fi

echo "Fetching the launcher manifest from $manifestURL" >> /var/log/spacelift/info.log
if manifest=$(curl --fail --silent --show-error --max-time 10 --retry 3 "$manifestURL" 2>>/var/log/spacelift/error.log) &&
  schemaVersion=$(echo "$manifest" | jq -er '.schemaVersion' 2>>/var/log/spacelift/error.log) &&
  launcherCommit=$(echo "$manifest" | jq -er '.sha' 2>>/var/log/spacelift/error.log) &&
  [[ "$schemaVersion" == "1" ]] &&
  [[ "$launcherCommit" =~ ^[0-9a-f]{40}$ ]]; then
  commitURL="https://downloads.${var.domain_name}/$manifestPrefix/$launcherCommit/spacelift-launcher"
  binaryURL="$commitURL"
  shaSumURL="$commitURL"_SHA256SUMS
  shaSumSigURL="$commitURL"_SHA256SUMS.sig
  echo "Using the launcher built from commit $launcherCommit" >> /var/log/spacelift/info.log
else
  echo "The launcher manifest is missing, invalid or has an unknown schemaVersion; falling back to the canonical names" >> /var/log/spacelift/info.log
fi

if [[ "${var.perform_unattended_upgrade_on_boot}" == "true" ]]; then
  echo "Updating packages" >> /var/log/spacelift/info.log
  apt-get update 1>>/var/log/spacelift/info.log 2>>/var/log/spacelift/error.log
  unattended-upgrade -d 1>>/var/log/spacelift/info.log 2>>/var/log/spacelift/error.log
fi

echo "Downloading Spacelift launcher from $binaryURL" >> /var/log/spacelift/info.log
curl "$binaryURL" --output /usr/bin/spacelift-launcher 2>>/var/log/spacelift/error.log
echo "Importing public GPG key" >> /var/log/spacelift/info.log
curl https://keys.openpgp.org/vks/v1/by-fingerprint/175FD97AD2358EFE02832978E302FB5AA29D88F7 | gpg --import 2>>/var/log/spacelift/error.log
echo "Downloading Spacelift launcher checksum file and signature" >> /var/log/spacelift/info.log
curl "$shaSumURL" --output spacelift-launcher_SHA256SUMS 2>>/var/log/spacelift/error.log
curl "$shaSumSigURL" --output spacelift-launcher_SHA256SUMS.sig 2>>/var/log/spacelift/error.log
echo "Verifying checksum signature..." >> /var/log/spacelift/info.log
gpg --verify spacelift-launcher_SHA256SUMS.sig 1>>/var/log/spacelift/info.log 2>>/var/log/spacelift/error.log
retStatus=$?
if [ $retStatus -eq 0 ]; then
    echo "OK!" >> /var/log/spacelift/info.log
else
    return $retStatus
fi
CHECKSUM=$(cut -f 1 -d ' ' spacelift-launcher_SHA256SUMS)
rm spacelift-launcher_SHA256SUMS spacelift-launcher_SHA256SUMS.sig
LAUNCHER_SHA=$(sha256sum /usr/bin/spacelift-launcher | cut -f 1 -d ' ')
echo "Verifying launcher binary..." >> /var/log/spacelift/info.log
if [[ "$CHECKSUM" == "$LAUNCHER_SHA" ]]; then
  echo "OK!" >> /var/log/spacelift/info.log
else
  echo "Checksum and launcher binary hash did not match" >> /var/log/spacelift/error.log
  return 1
fi
echo "Making the Spacelift launcher executable" >> /var/log/spacelift/info.log
chmod 755 /usr/bin/spacelift-launcher 2>>/var/log/spacelift/error.log

# Get instance metadata from Azure IMDS
echo "Retrieving Azure instance metadata" >> /var/log/spacelift/info.log
IMDS_RESPONSE=$(curl -s -H Metadata:true --noproxy "*" "http://169.254.169.254/metadata/instance?api-version=2021-02-01")
VM_NAME=$(echo "$IMDS_RESPONSE" | jq -r ".compute.name")
export SPACELIFT_METADATA_instance_id=$(echo "$VM_NAME" | grep -oE '[0-9]+$')
export SPACELIFT_METADATA_vm_resource_id=$(echo "$IMDS_RESPONSE" | jq -r ".compute.resourceId")
export SPACELIFT_METADATA_vmss_name=$(echo "$IMDS_RESPONSE" | jq -r ".compute.vmScaleSetName")
export SPACELIFT_METADATA_asg_id=$(echo "$IMDS_RESPONSE" | jq -r ".compute.vmScaleSetName")

# Write environment file for the systemd service.
# Dump the full environment so the launcher inherits everything exported above,
# including vars set via var.configuration (e.g. SPACELIFT_TOKEN, HTTP_PROXY).
mkdir -p /etc/spacelift
env > /etc/spacelift/env
chmod 600 /etc/spacelift/env

cat > /etc/systemd/system/spacelift-launcher.service <<UNIT
[Unit]
Description=Spacelift Launcher
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/spacelift/env
ExecStart=/usr/bin/spacelift-launcher
${local.systemd_stop_post}
KillMode=control-group
TimeoutStopSec=30
StandardOutput=append:/var/log/spacelift/info.log
StandardError=append:/var/log/spacelift/error.log
Restart=no
UNIT

systemctl daemon-reload
systemctl restart spacelift-launcher
echo "Spacelift launcher started as systemd service" >> /var/log/spacelift/info.log
}

if ! spacelift; then
  ${local.process_exit_command}
fi
  EOF

  worker_script = base64encode(
    join("\n", [
      local.worker_script_head,
      local.worker_comms_configuration,
      var.configuration,
      local.worker_script_tail,
    ])
  )

  user_data = <<EOF
#!/bin/bash

# Write the launcher script out to a file in the `per-boot` folder to ensure it restarts if the VM is rebooted
echo "${local.worker_script}" | base64 --decode > /var/lib/cloud/scripts/per-boot/spacelift-boot.sh
chmod 744 /var/lib/cloud/scripts/per-boot/spacelift-boot.sh

/var/lib/cloud/scripts/per-boot/spacelift-boot.sh
  EOF
}

resource "azurerm_linux_virtual_machine_scale_set" "this" {
  name                = local.namespace
  resource_group_name = var.resource_group.name
  location            = var.resource_group.location
  sku                 = var.vmss_sku

  instances                       = coalesce(try(var.autoscaling_configuration.scale.min, null), var.non_autoscaled_vmss_instances, 2)
  admin_username                  = var.admin_username
  admin_password                  = var.admin_password
  disable_password_authentication = var.admin_password == null

  dynamic "admin_ssh_key" {
    for_each = var.admin_public_key != null ? [0] : []
    content {
      username   = var.admin_username
      public_key = base64decode(var.admin_public_key)
    }
  }

  source_image_id = var.source_image_id

  dynamic "source_image_reference" {
    for_each = var.source_image_id == null ? [0] : []
    content {
      publisher = var.source_image_publisher
      offer     = var.source_image_offer
      sku       = var.source_image_sku
      version   = var.source_image_version
    }
  }

  dynamic "plan" {
    for_each = var.source_image_id == null ? [0] : []
    content {
      publisher = var.source_image_publisher
      name      = var.source_image_sku
      product   = var.source_image_offer
    }
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = var.os_disk_storage_account_type
  }

  network_interface {
    name    = "spacelift-worker-nic"
    primary = true

    ip_configuration {
      name                           = "internal"
      primary                        = true
      subnet_id                      = var.subnet_id
      application_security_group_ids = var.application_security_group_ids
    }
  }

  overprovision = var.overprovision

  dynamic "identity" {
    for_each = var.identity_type != null ? [0] : []
    content {
      type         = var.identity_type
      identity_ids = var.identity_ids
    }
  }

  custom_data = base64encode(replace(local.user_data, "\r\n", "\n"))

  scale_in {
    rule = "OldestVM"
  }

  lifecycle {
    precondition {
      condition     = var.worker_comms_protocol != "poll" || var.worker_comms_url != null
      error_message = "worker_comms_url must be set when worker_comms_protocol is \"poll\". Use https://app.spacelift.io for EU SaaS, https://app.us.spacelift.io for US SaaS, or the base URL of your self-hosted or FedRAMP Spacelift server."
    }
  }

  tags = merge(var.tags,
    {
      WorkerPoolID : var.worker_pool_id
    }
  )
}
