#!/bin/bash
# Reconcile a manually installed host with tf-vps-panel without deleting data.
set -u

APP_DIR="${TF_PANEL_APP_DIR:-/opt/tf-vps-panel}"
DATA_DIR="${TF_DATA_DIR:-/data}"
ISOS_DIR="$DATA_DIR/isos"
VMS_DIR="$DATA_DIR/vms"
NETWORK_NAME="${TF_NETWORK_NAME:-net-10.10.10}"
NETWORK_XML="$APP_DIR/config/net-10-10-10.xml"
TERRAFORM_VERSION="0.13.7"
PROVIDER_VERSION="0.6.2"
PROVIDER_SRC="$APP_DIR/provider/terraform-provider-libvirt"
PROVIDER_DIR="/root/.local/share/terraform/plugins/registry.terraform.io/dmacvicar/libvirt/$PROVIDER_VERSION/linux_amd64"

log() { printf '[tf-vps-panel] %s\n' "$*"; }
warn() { printf '[tf-vps-panel] WARNING: %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

configure_kvm() {
    log "Configuring KVM nested virtualization"
    install -d -m 755 /etc/modprobe.d
    cat > /etc/modprobe.d/kvm.conf <<'EOF'
options kvm_intel nested=1
options kvm_amd nested=1
EOF
    modprobe -r kvm_intel 2>/dev/null || true
    modprobe kvm_intel nested=1 2>/dev/null || true
    modprobe -r kvm_amd 2>/dev/null || true
    modprobe kvm_amd nested=1 2>/dev/null || true
}

configure_libvirt() {
    log "Starting libvirt"
    if [ -f /etc/libvirt/qemu.conf ]; then
        if grep -Eq '^[[:space:]]*security_driver[[:space:]]*=' /etc/libvirt/qemu.conf; then
            sed -i -E 's/^[[:space:]]*security_driver[[:space:]]*=.*/security_driver = "none"/' /etc/libvirt/qemu.conf
        else
            printf '\nsecurity_driver = "none"\n' >> /etc/libvirt/qemu.conf
        fi
    fi
    systemctl enable --now libvirtd 2>/dev/null || systemctl enable --now libvirt-bin 2>/dev/null || true
    systemctl restart libvirtd 2>/dev/null || true
}

configure_terraform() {
    if have terraform; then
        log "Using existing Terraform: $(terraform version 2>/dev/null | head -n1)"
        return 0
    fi
    log "Terraform not found; installing pinned version $TERRAFORM_VERSION"
    local zip="/tmp/terraform_${TERRAFORM_VERSION}_linux_amd64.zip"
    if have wget; then
        wget -q -O "$zip" "https://releases.hashicorp.com/terraform/$TERRAFORM_VERSION/terraform_${TERRAFORM_VERSION}_linux_amd64.zip"
    elif have curl; then
        curl -fsSL -o "$zip" "https://releases.hashicorp.com/terraform/$TERRAFORM_VERSION/terraform_${TERRAFORM_VERSION}_linux_amd64.zip"
    else
        warn "Neither wget nor curl is available; Terraform was not installed"
        return 0
    fi
    unzip -q -o "$zip" -d /usr/local/bin/
    chmod 755 /usr/local/bin/terraform
    rm -f "$zip"
}

configure_provider() {
    [ -f "$PROVIDER_SRC" ] || { warn "Provider binary missing at $PROVIDER_SRC"; return 0; }
    install -d -m 755 "$PROVIDER_DIR"
    install -m 755 "$PROVIDER_SRC" "$PROVIDER_DIR/terraform-provider-libvirt"
    log "Terraform libvirt provider registered for root"
}

configure_pools() {
    install -d -m 755 "$ISOS_DIR" "$VMS_DIR"
    virsh pool-info vms >/dev/null 2>&1 || virsh pool-define-as vms dir - - - - "$VMS_DIR" >/dev/null 2>&1 || warn "Could not define vms pool"
    virsh pool-info isos >/dev/null 2>&1 || virsh pool-define-as isos dir - - - - "$ISOS_DIR" >/dev/null 2>&1 || warn "Could not define isos pool"
    for pool in vms isos; do
        virsh pool-autostart "$pool" >/dev/null 2>&1 || true
        virsh pool-start "$pool" >/dev/null 2>&1 || true
        virsh pool-refresh "$pool" >/dev/null 2>&1 || true
    done
    log "Storage pools reconciled (existing contents preserved)"
}

configure_network() {
    if [ -f "$NETWORK_XML" ] && ! virsh net-info "$NETWORK_NAME" >/dev/null 2>&1; then
        virsh net-define "$NETWORK_XML" >/dev/null 2>&1 || warn "Could not define $NETWORK_NAME"
    fi
    virsh net-autostart "$NETWORK_NAME" >/dev/null 2>&1 || true
    virsh net-start "$NETWORK_NAME" >/dev/null 2>&1 || true
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    install -d -m 755 /etc/sysctl.d
    printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-kvm-forward.conf
    iptables -t nat -C POSTROUTING -s 10.10.10.0/24 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.10.10.0/24 -j MASQUERADE 2>/dev/null || true
    have netfilter-persistent && netfilter-persistent save >/dev/null 2>&1 || true
    log "Virtual network and NAT reconciled"
}

configure_service() {
    [ -f "$APP_DIR/server.py" ] && chmod 755 "$APP_DIR/server.py"
    [ -d "$APP_DIR/static" ] && chmod -R a+rX "$APP_DIR/static"
    [ -f "$APP_DIR/tf-vps-panel.service" ] && install -m 644 "$APP_DIR/tf-vps-panel.service" /etc/systemd/system/tf-vps-panel.service
    systemctl daemon-reload
    systemctl enable --now tf-vps-panel.service 2>/dev/null || warn "Dashboard service could not be started"
}

main() {
    [ "$(id -u)" -eq 0 ] || { warn "Run as root"; return 1; }
    configure_kvm
    configure_libvirt
    configure_terraform
    configure_provider
    configure_pools
    configure_network
    configure_service
    log "Host reconciliation completed; existing VM/image data was left untouched"
}

main "$@"
