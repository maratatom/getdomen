#!/bin/sh

# Domain-based (selective) routing for OpenWrt + AmneziaWG 2.0
# Adapted from itdoginfo getdomains-install.sh
# Packages: https://github.com/Slava-Shchipunov/awg-openwrt

#set -x

PKG_MANAGER=""
PKG_EXT=""
AWG_VERSION="2.0"

detect_package_manager() {
    if command -v apk >/dev/null 2>&1; then
        PKG_MANAGER="apk"
        PKG_EXT="apk"
    elif command -v opkg >/dev/null 2>&1; then
        PKG_MANAGER="opkg"
        PKG_EXT="ipk"
    else
        printf "\033[31;1mNo supported package manager found (apk/opkg).\033[0m\n"
        exit 1
    fi
}

pkg_update() {
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk update
    else
        opkg update
    fi
}

is_pkg_installed() {
    pkg_name="$1"
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk info -e "$pkg_name" >/dev/null 2>&1
    else
        opkg list-installed 2>/dev/null | grep -q "^${pkg_name} "
    fi
}

install_pkg() {
    pkg_name="$1"
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk add "$pkg_name"
    else
        opkg install "$pkg_name"
    fi
}

install_local_pkg() {
    pkg_file="$1"
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk add --allow-untrusted "$pkg_file"
    else
        opkg install "$pkg_file"
    fi
}

remove_pkg() {
    pkg_name="$1"
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk del "$pkg_name"
    else
        opkg remove "$pkg_name"
    fi
}

get_pkgarch() {
    PKGARCH_UBUS=$(ubus call system board 2>/dev/null | jsonfilter -e '@.release.arch' 2>/dev/null)
    if [ -n "$PKGARCH_UBUS" ]; then
        echo "$PKGARCH_UBUS"
        return
    fi

    if command -v opkg >/dev/null 2>&1; then
        opkg print-architecture | awk 'BEGIN {max=0} {if ($3 > max) {max = $3; arch = $2}} END {print arch}'
        return
    fi

    if [ -f /etc/openwrt_release ]; then
        PKGARCH_RELEASE=$(grep "^DISTRIB_ARCH='" /etc/openwrt_release | cut -d"'" -f2)
        if [ -n "$PKGARCH_RELEASE" ]; then
            echo "$PKGARCH_RELEASE"
            return
        fi
    fi

    if command -v apk >/dev/null 2>&1; then
        apk --print-arch
        return
    fi

    uname -m
}

download_package() {
    pkg_base_name="$1"
    pkg_postfix_base="$2"
    awg_dir="$3"
    base_url="$4"

    preferred_file="${pkg_base_name}${pkg_postfix_base}.${PKG_EXT}"
    preferred_url="${base_url}${preferred_file}"
    if wget -q -O "$awg_dir/$preferred_file" "$preferred_url" && [ -s "$awg_dir/$preferred_file" ]; then
        echo "$preferred_file"
        return 0
    fi
    rm -f "$awg_dir/$preferred_file"

    if [ "$PKG_EXT" = "apk" ]; then
        fallback_ext="ipk"
    else
        fallback_ext="apk"
    fi

    fallback_file="${pkg_base_name}${pkg_postfix_base}.${fallback_ext}"
    fallback_url="${base_url}${fallback_file}"
    if wget -q -O "$awg_dir/$fallback_file" "$fallback_url" && [ -s "$awg_dir/$fallback_file" ]; then
        echo "$fallback_file"
        return 0
    fi
    rm -f "$awg_dir/$fallback_file"

    return 1
}

detect_awg_version() {
    VERSION=$(ubus call system board | jsonfilter -e '@.release.version')
    MAJOR_VERSION=$(echo "$VERSION" | cut -d '.' -f 1)
    MINOR_VERSION=$(echo "$VERSION" | cut -d '.' -f 2)
    PATCH_VERSION=$(echo "$VERSION" | cut -d '.' -f 3)
    PATCH_VERSION=${PATCH_VERSION:-0}

    # AWG 2.0 packages: OpenWrt >= 23.05.6, >= 24.10.3, or any 25.x+
    if [ "$MAJOR_VERSION" -gt 24 ] || \
       [ "$MAJOR_VERSION" -eq 24 -a "$MINOR_VERSION" -gt 10 ] || \
       [ "$MAJOR_VERSION" -eq 24 -a "$MINOR_VERSION" -eq 10 -a "$PATCH_VERSION" -ge 3 ] || \
       [ "$MAJOR_VERSION" -eq 23 -a "$MINOR_VERSION" -eq 5 -a "$PATCH_VERSION" -ge 6 ]; then
        AWG_VERSION="2.0"
    else
        AWG_VERSION="1.0"
    fi
}

check_repo() {
    printf "\033[32;1mChecking OpenWrt repo availability...\033[0m\n"
    if [ "$PKG_MANAGER" = "apk" ]; then
        if ! pkg_update >/dev/null 2>&1; then
            printf "\033[33;1mapk update failed — syncing time and retrying...\033[0m\n"
            ntpd -q -p ptbtime1.ptb.de 2>/dev/null || true
            sleep 2
            if ! pkg_update >/dev/null 2>&1; then
                printf "\033[31;1mapk failed. Check internet or date. Force NTP: ntpd -q -p ptbtime1.ptb.de\033[0m\n"
                exit 1
            fi
        fi
    else
        if pkg_update 2>&1 | grep -q "Failed to download"; then
            printf "\033[33;1mopkg update failed — syncing time and retrying...\033[0m\n"
            ntpd -q -p ptbtime1.ptb.de 2>/dev/null || true
            sleep 2
            if pkg_update 2>&1 | grep -q "Failed to download"; then
                printf "\033[31;1mopkg failed. Check internet or date. Force NTP: ntpd -q -p ptbtime1.ptb.de\033[0m\n"
                exit 1
            fi
        fi
    fi
}

route_vpn() {
    if [ "$TUNNEL" = awg ]; then
cat << EOF > /etc/hotplug.d/iface/30-vpnroute
#!/bin/sh

ip route add table vpn default dev awg0
EOF
    fi

    cp /etc/hotplug.d/iface/30-vpnroute /etc/hotplug.d/net/30-vpnroute
}

add_mark() {
    grep -q "99 vpn" /etc/iproute2/rt_tables || echo '99 vpn' >> /etc/iproute2/rt_tables

    if ! uci show network | grep -q mark0x1; then
        printf "\033[32;1mConfigure mark rule\033[0m\n"
        uci add network rule
        uci set network.@rule[-1].name='mark0x1'
        uci set network.@rule[-1].mark='0x1'
        uci set network.@rule[-1].priority='100'
        uci set network.@rule[-1].lookup='vpn'
        uci commit network
    fi
}

read_awg_obfuscation_params() {
    printf "\033[34;1mAmneziaWG obfuscation params from [Interface]\033[0m\n"
    printf "H1-H4 may be a single value or a range (e.g. 123456-123500)\n"

    read -r -p "Enter Jc value:"$'\n' AWG_JC
    read -r -p "Enter Jmin value:"$'\n' AWG_JMIN
    read -r -p "Enter Jmax value:"$'\n' AWG_JMAX
    read -r -p "Enter S1 value:"$'\n' AWG_S1
    read -r -p "Enter S2 value:"$'\n' AWG_S2
    read -r -p "Enter H1 value:"$'\n' AWG_H1
    read -r -p "Enter H2 value:"$'\n' AWG_H2
    read -r -p "Enter H3 value:"$'\n' AWG_H3
    read -r -p "Enter H4 value:"$'\n' AWG_H4

    AWG_S3=""
    AWG_S4=""
    AWG_I1=""
    AWG_I2=""
    AWG_I3=""
    AWG_I4=""
    AWG_I5=""

    if [ "$AWG_VERSION" = "2.0" ]; then
        printf "\033[34;1mAmneziaWG 2.0 params (optional — leave blank to skip)\033[0m\n"
        read -r -p "Enter S3 value [optional]:"$'\n' AWG_S3
        read -r -p "Enter S4 value [optional]:"$'\n' AWG_S4
        read -r -p "Enter I1 value [optional, e.g. <r 128>]:"$'\n' AWG_I1
        read -r -p "Enter I2 value [optional]:"$'\n' AWG_I2
        read -r -p "Enter I3 value [optional]:"$'\n' AWG_I3
        read -r -p "Enter I4 value [optional]:"$'\n' AWG_I4
        read -r -p "Enter I5 value [optional]:"$'\n' AWG_I5
    fi
}

apply_awg_obfuscation_uci() {
    iface="$1"

    uci set network."${iface}".awg_jc="$AWG_JC"
    uci set network."${iface}".awg_jmin="$AWG_JMIN"
    uci set network."${iface}".awg_jmax="$AWG_JMAX"
    uci set network."${iface}".awg_s1="$AWG_S1"
    uci set network."${iface}".awg_s2="$AWG_S2"
    uci set network."${iface}".awg_h1="$AWG_H1"
    uci set network."${iface}".awg_h2="$AWG_H2"
    uci set network."${iface}".awg_h3="$AWG_H3"
    uci set network."${iface}".awg_h4="$AWG_H4"

    if [ "$AWG_VERSION" = "2.0" ]; then
        [ -n "$AWG_S3" ] && uci set network."${iface}".awg_s3="$AWG_S3"
        [ -n "$AWG_S4" ] && uci set network."${iface}".awg_s4="$AWG_S4"
        [ -n "$AWG_I1" ] && uci set network."${iface}".awg_i1="$AWG_I1"
        [ -n "$AWG_I2" ] && uci set network."${iface}".awg_i2="$AWG_I2"
        [ -n "$AWG_I3" ] && uci set network."${iface}".awg_i3="$AWG_I3"
        [ -n "$AWG_I4" ] && uci set network."${iface}".awg_i4="$AWG_I4"
        [ -n "$AWG_I5" ] && uci set network."${iface}".awg_i5="$AWG_I5"
    fi
}

add_tunnel() {
    echo "Select tunnel for selective routing:"
    echo "1) AmneziaWG 2.0"
    echo "2) AmneziaWG 2.0 For YouTube (internal table)"
    echo "3) Skip tunnel setup (configure manually later)"

    while true; do
        read -r -p '' TUNNEL
        case $TUNNEL in
        1)
            TUNNEL=awg
            break
            ;;
        2)
            TUNNEL=awgForYoutube
            break
            ;;
        3)
            echo "Skip"
            TUNNEL=0
            break
            ;;
        *)
            echo "Choose from the following options"
            ;;
        esac
    done

    if [ "$TUNNEL" = 'awgForYoutube' ]; then
        add_internal_awg
    fi

    if [ "$TUNNEL" = 'awg' ]; then
        printf "\033[32;1mConfigure AmneziaWG ${AWG_VERSION}\033[0m\n"

        install_awg_packages

        route_vpn

        read -r -p "Enter the private key (from [Interface]):"$'\n' AWG_PRIVATE_KEY

        while true; do
            read -r -p "Enter internal IP address with subnet, example 192.168.100.5/24 (Address from [Interface]):"$'\n' AWG_IP
            if echo "$AWG_IP" | egrep -oq '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+$'; then
                break
            else
                echo "This IP is not valid. Please repeat"
            fi
        done

        read_awg_obfuscation_params

        read -r -p "Enter the public key (from [Peer]):"$'\n' AWG_PUBLIC_KEY
        read -r -p "If use PresharedKey, Enter this (from [Peer]). If you don't use leave blank:"$'\n' AWG_PRESHARED_KEY
        read -r -p "Enter Endpoint host without port (Domain or IP) (from [Peer]):"$'\n' AWG_ENDPOINT

        read -r -p "Enter Endpoint host port (from [Peer]) [51820]:"$'\n' AWG_ENDPOINT_PORT
        AWG_ENDPOINT_PORT=${AWG_ENDPOINT_PORT:-51820}

        uci set network.awg0=interface
        uci set network.awg0.proto='amneziawg'
        uci set network.awg0.private_key="$AWG_PRIVATE_KEY"
        uci set network.awg0.listen_port='51820'
        uci set network.awg0.addresses="$AWG_IP"

        apply_awg_obfuscation_uci awg0

        if ! uci show network | grep -q amneziawg_awg0; then
            uci add network amneziawg_awg0
        fi

        uci set network.@amneziawg_awg0[0]=amneziawg_awg0
        uci set network.@amneziawg_awg0[0].name='awg0_client'
        uci set network.@amneziawg_awg0[0].public_key="$AWG_PUBLIC_KEY"
        [ -n "$AWG_PRESHARED_KEY" ] && uci set network.@amneziawg_awg0[0].preshared_key="$AWG_PRESHARED_KEY"
        uci set network.@amneziawg_awg0[0].route_allowed_ips='0'
        uci set network.@amneziawg_awg0[0].persistent_keepalive='25'
        uci set network.@amneziawg_awg0[0].endpoint_host="$AWG_ENDPOINT"
        uci set network.@amneziawg_awg0[0].allowed_ips='0.0.0.0/0'
        uci set network.@amneziawg_awg0[0].endpoint_port="$AWG_ENDPOINT_PORT"
        uci commit network
    fi
}

free_memory() {
    sync
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
}

ensure_dnsmasq_service() {
    if [ -x /etc/init.d/dnsmasq ]; then
        return 0
    fi
    printf "\033[31;1mdnsmasq init script missing — restoring plain dnsmasq...\033[0m\n"
    install_pkg dnsmasq || true
    if [ ! -x /etc/init.d/dnsmasq ]; then
        printf "\033[31;1mCRITICAL: DNS is broken. Install dnsmasq or dnsmasq-full manually before reboot.\033[0m\n"
        return 1
    fi
    return 0
}

dnsmasqfull() {
    mkdir -p /tmp/dnsmasq.d

    if is_pkg_installed dnsmasq-full; then
        printf "\033[32;1mdnsmasq-full already installed\033[0m\n"
        return 0
    fi

    printf "\033[32;1mInstalling dnsmasq-full (needed for nftset / selective routing)...\033[0m\n"
    free_memory

    if [ "$PKG_MANAGER" = "opkg" ]; then
        cd /tmp/ || true
        if ! opkg download dnsmasq-full; then
            printf "\033[31;1mFailed to download dnsmasq-full. Keeping current dnsmasq.\033[0m\n"
            return 1
        fi
        remove_pkg dnsmasq
        if opkg install dnsmasq-full --cache /tmp/; then
            [ -f /etc/config/dhcp-opkg ] && cp /etc/config/dhcp /etc/config/dhcp-old && mv /etc/config/dhcp-opkg /etc/config/dhcp
        else
            printf "\033[31;1mdnsmasq-full install failed (OOM?). Restoring dnsmasq...\033[0m\n"
            install_pkg dnsmasq || true
        fi
    else
        # apk: dnsmasq-full replaces dnsmasq — must restore on failure
        if ! apk add dnsmasq-full; then
            printf "\033[31;1mdnsmasq-full install failed (OOM/flash?). Restoring dnsmasq...\033[0m\n"
            free_memory
            apk add dnsmasq || true
        fi
    fi

    if is_pkg_installed dnsmasq-full && [ -x /etc/init.d/dnsmasq ]; then
        printf "\033[32;1mdnsmasq-full installed successfully\033[0m\n"
        return 0
    fi

    ensure_dnsmasq_service
    if is_pkg_installed dnsmasq-full; then
        return 0
    fi

    printf "\033[33;1mWarning: dnsmasq-full is not installed. Domain nftset routing will not work fully.\033[0m\n"
    printf "\033[33;1mOn low-RAM devices (e.g. Mi 4A 100M) use a custom image with dnsmasq-full baked in.\033[0m\n"
    return 1
}

dnsmasqconfdir() {
    mkdir -p /tmp/dnsmasq.d

    if [ "$VERSION_ID" -ge 24 ]; then
        if uci get dhcp.@dnsmasq[0].confdir 2>/dev/null | grep -q /tmp/dnsmasq.d; then
            printf "\033[32;1mconfdir already set\033[0m\n"
        else
            printf "\033[32;1mSetting confdir\033[0m\n"
            uci set dhcp.@dnsmasq[0].confdir='/tmp/dnsmasq.d'
            uci commit dhcp
        fi
    fi
}

remove_forwarding() {
    if [ -n "$forward_id" ]; then
        while uci -q delete firewall.@forwarding["$forward_id"]; do :; done
    fi
}

add_zone() {
    if [ "$TUNNEL" = 0 ]; then
        printf "\033[32;1mZone setting skipped\033[0m\n"
    elif uci show firewall | grep -q "@zone.*name='$TUNNEL'"; then
        printf "\033[32;1mZone already exist\033[0m\n"
    else
        printf "\033[32;1mCreate zone\033[0m\n"

        zone_awg_id=$(uci show firewall | grep -E '@zone.*awg0' | awk -F '[][{}]' '{print $2}' | head -n 1)
        if [ "$zone_awg_id" = 0 ] || [ "$zone_awg_id" = 1 ]; then
            printf "\033[31;1mawg0 zone has an identifier of 0 or 1. Fix firewall: lan/wan should be 0 and 1.\033[0m\n"
            exit 1
        fi
        if [ -n "$zone_awg_id" ]; then
            while uci -q delete firewall.@zone["$zone_awg_id"]; do :; done
        fi

        uci add firewall zone
        uci set firewall.@zone[-1].name="$TUNNEL"
        if [ "$TUNNEL" = awg ]; then
            uci set firewall.@zone[-1].network='awg0'
        fi
        uci set firewall.@zone[-1].forward='REJECT'
        uci set firewall.@zone[-1].output='ACCEPT'
        uci set firewall.@zone[-1].input='REJECT'
        uci set firewall.@zone[-1].masq='1'
        uci set firewall.@zone[-1].mtu_fix='1'
        uci set firewall.@zone[-1].family='ipv4'
        uci commit firewall
    fi

    if [ "$TUNNEL" = 0 ]; then
        printf "\033[32;1mForwarding setting skipped\033[0m\n"
    elif uci show firewall | grep -q "@forwarding.*name='$TUNNEL-lan'"; then
        printf "\033[32;1mForwarding already configured\033[0m\n"
    else
        printf "\033[32;1mConfigured forwarding\033[0m\n"

        if [ "$TUNNEL" != "awg" ]; then
            forward_id=$(uci show firewall | grep -E "@forwarding.*dest='awg'" | awk -F '[][{}]' '{print $2}' | head -n 1)
            remove_forwarding
        fi

        uci add firewall forwarding
        uci set firewall.@forwarding[-1]=forwarding
        uci set firewall.@forwarding[-1].name="$TUNNEL-lan"
        uci set firewall.@forwarding[-1].dest="$TUNNEL"
        uci set firewall.@forwarding[-1].src='lan'
        uci set firewall.@forwarding[-1].family='ipv4'
        uci commit firewall
    fi
}

add_set() {
    if uci show firewall | grep -q "@ipset.*name='vpn_domains'"; then
        printf "\033[32;1mSet already exist\033[0m\n"
    else
        printf "\033[32;1mCreate set\033[0m\n"
        uci add firewall ipset
        uci set firewall.@ipset[-1].name='vpn_domains'
        uci set firewall.@ipset[-1].match='dst_net'
        uci commit firewall
    fi
    if uci show firewall | grep -q "@rule.*name='mark_domains'"; then
        printf "\033[32;1mRule for set already exist\033[0m\n"
    else
        printf "\033[32;1mCreate rule set\033[0m\n"
        uci add firewall rule
        uci set firewall.@rule[-1]=rule
        uci set firewall.@rule[-1].name='mark_domains'
        uci set firewall.@rule[-1].src='lan'
        uci set firewall.@rule[-1].dest='*'
        uci set firewall.@rule[-1].proto='all'
        uci set firewall.@rule[-1].ipset='vpn_domains'
        uci set firewall.@rule[-1].set_mark='0x1'
        uci set firewall.@rule[-1].target='MARK'
        uci set firewall.@rule[-1].family='ipv4'
        uci commit firewall
    fi
}

restart_dnsmasq() {
    if [ -x /etc/init.d/dnsmasq ]; then
        /etc/init.d/dnsmasq restart
    else
        printf "\033[33;1mWarning: /etc/init.d/dnsmasq not found — skip dnsmasq restart\033[0m\n"
    fi
}

add_dns_resolver() {
    DISK=$(df -m / | awk 'NR==2{ print $2 }')
    if [ -n "$DISK" ] && [ "$DISK" -lt 32 ]; then
        printf "\033[33;1mFlash < 32MB — skipping DNSCrypt/Stubby (not safe on this device).\033[0m\n"
        printf "\033[33;1mISP DNS spoofing: use encrypted DNS later on a bigger router, or bake it into the image.\033[0m\n"
        return 0
    fi

    echo "Configure DNSCrypt2 or Stubby? It matters if your ISP spoofs DNS"
    echo "On low-flash/low-RAM routers choose 1."
    echo "Select:"
    echo "1) No [Default]"
    echo "2) DNSCrypt2"
    echo "3) Stubby"

    while true; do
        read -r -p '' DNS_RESOLVER
        # empty Enter = skip
        DNS_RESOLVER=${DNS_RESOLVER:-1}
        case $DNS_RESOLVER in
        1)
            echo "Skipped"
            break
            ;;
        2)
            DNS_RESOLVER=DNSCRYPT
            break
            ;;
        3)
            DNS_RESOLVER=STUBBY
            break
            ;;
        *)
            echo "Choose from the following options"
            ;;
        esac
    done

    if [ "$DNS_RESOLVER" = 'DNSCRYPT' ]; then
        if is_pkg_installed dnscrypt-proxy2; then
            printf "\033[32;1mDNSCrypt2 already installed\033[0m\n"
        else
            printf "\033[32;1mInstalling dnscrypt-proxy2\033[0m\n"
            if ! install_pkg dnscrypt-proxy2; then
                printf "\033[33;1mWarning: dnscrypt-proxy2 install failed — continue without it\033[0m\n"
                return 0
            fi
            if grep -q "# server_names" /etc/dnscrypt-proxy2/dnscrypt-proxy.toml; then
                sed -i "s/^# server_names =.*/server_names = [\'google\', \'cloudflare\', \'scaleway-fr\', \'yandex\']/g" /etc/dnscrypt-proxy2/dnscrypt-proxy.toml
            fi

            printf "\033[32;1mDNSCrypt restart\033[0m\n"
            service dnscrypt-proxy restart
            printf "\033[32;1mDNSCrypt needs to load the relays list. Please wait\033[0m\n"
            sleep 30

            if [ -f /etc/dnscrypt-proxy2/relays.md ]; then
                uci set dhcp.@dnsmasq[0].noresolv="1"
                uci -q delete dhcp.@dnsmasq[0].server
                uci add_list dhcp.@dnsmasq[0].server="127.0.0.53#53"
                uci add_list dhcp.@dnsmasq[0].server='/use-application-dns.net/'
                uci commit dhcp

                printf "\033[32;1mDnsmasq restart\033[0m\n"
                restart_dnsmasq
            else
                printf "\033[31;1mDNSCrypt did not download relays list. Re-run DNSCrypt install.\033[0m\n"
            fi
        fi
    fi

    if [ "$DNS_RESOLVER" = 'STUBBY' ]; then
        printf "\033[32;1mConfigure Stubby\033[0m\n"

        if is_pkg_installed stubby; then
            printf "\033[32;1mStubby already installed\033[0m\n"
        else
            printf "\033[32;1mInstalling stubby\033[0m\n"
            if ! install_pkg stubby; then
                printf "\033[33;1mWarning: stubby install failed — continue without it\033[0m\n"
                return 0
            fi

            printf "\033[32;1mConfigure Dnsmasq for Stubby\033[0m\n"
            uci set dhcp.@dnsmasq[0].noresolv="1"
            uci -q delete dhcp.@dnsmasq[0].server
            uci add_list dhcp.@dnsmasq[0].server="127.0.0.1#5453"
            uci add_list dhcp.@dnsmasq[0].server='/use-application-dns.net/'
            uci commit dhcp

            printf "\033[32;1mDnsmasq restart\033[0m\n"
            restart_dnsmasq
        fi
    fi
}

add_packages() {
    # Only curl is useful. Never install wget via apk/opkg — it often pulls
    # wget-nossl and breaks HTTPS for the package manager.
    # Never install nano — wastes flash on small routers.
    if command -v curl >/dev/null 2>&1 || is_pkg_installed curl; then
        printf "\033[32;1mcurl already available\033[0m\n"
    else
        printf "\033[32;1mInstalling curl...\033[0m\n"
        if install_pkg curl && command -v curl >/dev/null 2>&1; then
            printf "\033[32;1mcurl installed successfully\033[0m\n"
        else
            printf "\033[33;1mWarning: curl install failed.\033[0m\n"
            if command -v wget >/dev/null 2>&1 || command -v uclient-fetch >/dev/null 2>&1; then
                printf "\033[33;1mBuilt-in wget/uclient-fetch is present — continuing.\033[0m\n"
            else
                printf "\033[31;1mNo downloader available (curl/wget). Install curl manually and re-run.\033[0m\n"
                exit 1
            fi
        fi
    fi
}

add_getdomains() {
    echo "Choose your country"
    echo "Select:"
    echo "1) Russia inside. You are inside Russia"
    echo "2) Russia outside. You are outside Russia, but need access to Russian resources"
    echo "3) Ukraine. uablacklist.net list"
    echo "4) Skip script creation"

    while true; do
        read -r -p '' COUNTRY
        case $COUNTRY in
        1)
            COUNTRY=russia_inside
            break
            ;;
        2)
            COUNTRY=russia_outside
            break
            ;;
        3)
            COUNTRY=ukraine
            break
            ;;
        4)
            echo "Skipped"
            COUNTRY=0
            break
            ;;
        *)
            echo "Choose from the following options"
            ;;
        esac
    done

    if [ "$COUNTRY" = 'russia_inside' ]; then
        EOF_DOMAINS=DOMAINS=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Russia/inside-dnsmasq-nfset.lst
    elif [ "$COUNTRY" = 'russia_outside' ]; then
        EOF_DOMAINS=DOMAINS=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Russia/outside-dnsmasq-nfset.lst
    elif [ "$COUNTRY" = 'ukraine' ]; then
        EOF_DOMAINS=DOMAINS=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Ukraine/inside-dnsmasq-nfset.lst
    fi

    if [ "$COUNTRY" != '0' ]; then
        printf "\033[32;1mCreate script /etc/init.d/getdomains\033[0m\n"

cat << EOF > /etc/init.d/getdomains
#!/bin/sh /etc/rc.common

START=99
STOP=10

wait_for_network() {
    i=0
    while [ "\$i" -lt 60 ]; do
        ping -c1 -W2 1.1.1.1 >/dev/null 2>&1 && return 0
        i=\$((i+1))
        sleep 2
    done
    return 1
}

wait_for_dns() {
    i=0
    while [ "\$i" -lt 30 ]; do
        nslookup github.com 127.0.0.1 >/dev/null 2>&1 && return 0
        i=\$((i+1))
        sleep 2
    done
    return 1
}

start() {
    $EOF_DOMAINS
EOF
cat << 'EOF' >> /etc/init.d/getdomains
    mkdir -p /tmp/dnsmasq.d

    logger -t getdomains "start"

    if ! wait_for_network; then
        logger -t getdomains "network not ready"
        return 1
    fi

    if ! wait_for_dns; then
        logger -t getdomains "dns not ready"
        return 1
    fi

    count=0
    while true; do
        if curl -fsSL -m 15 -o /tmp/dnsmasq.d/domains.lst "$DOMAINS"; then
            logger -t getdomains "download ok"
            break
        fi

        count=$((count+1))
        logger -t getdomains "download failed, attempt $count"
        if [ "$count" -ge 30 ]; then
            logger -t getdomains "giving up after 30 attempts"
            return 1
        fi
        sleep 5
    done

    if [ ! -s /tmp/dnsmasq.d/domains.lst ]; then
        logger -t getdomains "domains.lst missing or empty"
        return 1
    fi

    if dnsmasq --conf-file=/tmp/dnsmasq.d/domains.lst --test 2>&1 | grep -q "syntax check OK"; then
        if [ -x /etc/init.d/dnsmasq ]; then
            /etc/init.d/dnsmasq restart
            logger -t getdomains "dnsmasq restarted"
        fi
    else
        logger -t getdomains "syntax check failed"
        return 1
    fi

    return 0
}
EOF

        chmod +x /etc/init.d/getdomains
        /etc/init.d/getdomains enable

        # Hotplug: re-download domain list after WAN is up (survives boot race)
        printf "\033[32;1mCreate hotplug /etc/hotplug.d/iface/99-getdomains\033[0m\n"
cat << 'EOF' > /etc/hotplug.d/iface/99-getdomains
#!/bin/sh
[ "$ACTION" = "ifup" ] || exit 0
[ "$INTERFACE" = "wan" ] || exit 0

# Avoid overlapping starts
[ -f /var/lock/getdomains.hotplug ] && exit 0
touch /var/lock/getdomains.hotplug
sleep 15
/etc/init.d/getdomains start
rm -f /var/lock/getdomains.hotplug
EOF
        chmod +x /etc/hotplug.d/iface/99-getdomains

        if crontab -l 2>/dev/null | grep -q '/etc/init.d/getdomains start'; then
            printf "\033[32;1mCrontab already configured\033[0m\n"
            if ! crontab -l 2>/dev/null | grep -q '@reboot.*getdomains'; then
                crontab -l 2>/dev/null | { cat; echo "@reboot sleep 90 && /etc/init.d/getdomains start"; } | crontab -
                /etc/init.d/cron restart
            fi
        else
            crontab -l 2>/dev/null | {
                cat
                echo "0 */8 * * * /etc/init.d/getdomains start"
                echo "@reboot sleep 90 && /etc/init.d/getdomains start"
            } | crontab -
            printf "\033[32;1mIgnore crontab error on first install — this is normal\033[0m\n"
            /etc/init.d/cron restart
        fi

        printf "\033[32;1mStart script\033[0m\n"
        /etc/init.d/getdomains start
    fi
}

add_internal_awg() {
    printf "\033[32;1mConfigure AmneziaWG (YouTube / internal table)\033[0m\n"

    INTERFACE_NAME="awg1"
    CONFIG_NAME="amneziawg_awg1"
    ZONE_NAME="awg_internal"

    install_awg_packages

    read -r -p "Enter the private key (from [Interface]):"$'\n' WG_PRIVATE_KEY_INT

    while true; do
        read -r -p "Enter internal IP address with subnet, example 192.168.100.5/24 (from [Interface]):"$'\n' WG_IP
        if echo "$WG_IP" | egrep -oq '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+$'; then
            break
        else
            echo "This IP is not valid. Please repeat"
        fi
    done

    read -r -p "Enter the public key (from [Peer]):"$'\n' WG_PUBLIC_KEY_INT
    read -r -p "If use PresharedKey, Enter this (from [Peer]). If you don't use leave blank:"$'\n' WG_PRESHARED_KEY_INT
    read -r -p "Enter Endpoint host without port (Domain or IP) (from [Peer]):"$'\n' WG_ENDPOINT_INT

    read -r -p "Enter Endpoint host port (from [Peer]) [51820]:"$'\n' WG_ENDPOINT_PORT_INT
    WG_ENDPOINT_PORT_INT=${WG_ENDPOINT_PORT_INT:-51820}

    read_awg_obfuscation_params

    uci set network.${INTERFACE_NAME}=interface
    uci set network.${INTERFACE_NAME}.proto='amneziawg'
    uci set network.${INTERFACE_NAME}.private_key="$WG_PRIVATE_KEY_INT"
    uci set network.${INTERFACE_NAME}.listen_port='51821'
    uci set network.${INTERFACE_NAME}.addresses="$WG_IP"

    apply_awg_obfuscation_uci "$INTERFACE_NAME"

    if ! uci show network | grep -q ${CONFIG_NAME}; then
        uci add network ${CONFIG_NAME}
    fi

    uci set network.@${CONFIG_NAME}[0]=$CONFIG_NAME
    uci set network.@${CONFIG_NAME}[0].name="${INTERFACE_NAME}_client"
    uci set network.@${CONFIG_NAME}[0].public_key="$WG_PUBLIC_KEY_INT"
    [ -n "$WG_PRESHARED_KEY_INT" ] && uci set network.@${CONFIG_NAME}[0].preshared_key="$WG_PRESHARED_KEY_INT"
    uci set network.@${CONFIG_NAME}[0].route_allowed_ips='0'
    uci set network.@${CONFIG_NAME}[0].persistent_keepalive='25'
    uci set network.@${CONFIG_NAME}[0].endpoint_host="$WG_ENDPOINT_INT"
    uci set network.@${CONFIG_NAME}[0].allowed_ips='0.0.0.0/0'
    uci set network.@${CONFIG_NAME}[0].endpoint_port="$WG_ENDPOINT_PORT_INT"
    uci commit network

    grep -q "110 vpninternal" /etc/iproute2/rt_tables || echo '110 vpninternal' >> /etc/iproute2/rt_tables

    if ! uci show network | grep -q mark0x2; then
        printf "\033[32;1mConfigure mark rule\033[0m\n"
        uci add network rule
        uci set network.@rule[-1].name='mark0x2'
        uci set network.@rule[-1].mark='0x2'
        uci set network.@rule[-1].priority='110'
        uci set network.@rule[-1].lookup='vpninternal'
        uci commit network
    fi

    if ! uci show network | grep -q vpn_route_internal; then
        printf "\033[32;1mAdd route\033[0m\n"
        uci set network.vpn_route_internal=route
        uci set network.vpn_route_internal.name='vpninternal'
        uci set network.vpn_route_internal.interface=$INTERFACE_NAME
        uci set network.vpn_route_internal.table='vpninternal'
        uci set network.vpn_route_internal.target='0.0.0.0/0'
        uci commit network
    fi

    if ! uci show firewall | grep -q "@zone.*name='${ZONE_NAME}'"; then
        printf "\033[32;1mZone Create\033[0m\n"
        uci add firewall zone
        uci set firewall.@zone[-1].name=$ZONE_NAME
        uci set firewall.@zone[-1].network=$INTERFACE_NAME
        uci set firewall.@zone[-1].forward='REJECT'
        uci set firewall.@zone[-1].output='ACCEPT'
        uci set firewall.@zone[-1].input='REJECT'
        uci set firewall.@zone[-1].masq='1'
        uci set firewall.@zone[-1].mtu_fix='1'
        uci set firewall.@zone[-1].family='ipv4'
        uci commit firewall
    fi

    if ! uci show firewall | grep -q "@forwarding.*name='${ZONE_NAME}'"; then
        printf "\033[32;1mConfigured forwarding\033[0m\n"
        uci add firewall forwarding
        uci set firewall.@forwarding[-1]=forwarding
        uci set firewall.@forwarding[-1].name="${ZONE_NAME}-lan"
        uci set firewall.@forwarding[-1].dest=${ZONE_NAME}
        uci set firewall.@forwarding[-1].src='lan'
        uci set firewall.@forwarding[-1].family='ipv4'
        uci commit firewall
    fi

    if uci show firewall | grep -q "@ipset.*name='vpn_domains_internal'"; then
        printf "\033[32;1mSet already exist\033[0m\n"
    else
        printf "\033[32;1mCreate set\033[0m\n"
        uci add firewall ipset
        uci set firewall.@ipset[-1].name='vpn_domains_internal'
        uci set firewall.@ipset[-1].match='dst_net'
        uci commit firewall
    fi

    if uci show firewall | grep -q "@rule.*name='mark_domains_intenal'"; then
        printf "\033[32;1mRule for set already exist\033[0m\n"
    else
        printf "\033[32;1mCreate rule set\033[0m\n"
        uci add firewall rule
        uci set firewall.@rule[-1]=rule
        uci set firewall.@rule[-1].name='mark_domains_intenal'
        uci set firewall.@rule[-1].src='lan'
        uci set firewall.@rule[-1].dest='*'
        uci set firewall.@rule[-1].proto='all'
        uci set firewall.@rule[-1].ipset='vpn_domains_internal'
        uci set firewall.@rule[-1].set_mark='0x2'
        uci set firewall.@rule[-1].target='MARK'
        uci set firewall.@rule[-1].family='ipv4'
        uci commit firewall
    fi

    if uci show dhcp | grep -q "@ipset.*name='vpn_domains_internal'"; then
        printf "\033[32;1mDomain on vpn_domains_internal already exist\033[0m\n"
    else
        printf "\033[32;1mCreate domain for vpn_domains_internal\033[0m\n"
        uci add dhcp ipset
        uci add_list dhcp.@ipset[-1].name='vpn_domains_internal'
        uci add_list dhcp.@ipset[-1].domain='youtube.com'
        uci add_list dhcp.@ipset[-1].domain='googlevideo.com'
        uci add_list dhcp.@ipset[-1].domain='youtubekids.com'
        uci add_list dhcp.@ipset[-1].domain='googleapis.com'
        uci add_list dhcp.@ipset[-1].domain='ytimg.com'
        uci add_list dhcp.@ipset[-1].domain='ggpht.com'
        uci commit dhcp
    fi

    if [ -f /etc/init.d/getdomains ]; then
        # Insert after successful download, before syntax check
        if ! grep -q 'youtube.com\\|ytimg.com' /etc/init.d/getdomains; then
            sed -i "/download ok/a\\
            sed -i '/youtube.com\\\\|ytimg.com\\\\|ggpht.com\\\\|googlevideo.com\\\\|googleapis.com\\\\|youtubekids.com/d' /tmp/dnsmasq.d/domains.lst" /etc/init.d/getdomains
        fi
    fi

    service dnsmasq restart
    service network restart

    exit 0
}

install_awg_packages() {
    free_memory

    PKGARCH=$(get_pkgarch)
    TARGET=$(ubus call system board | jsonfilter -e '@.release.target' | cut -d '/' -f 1)
    SUBTARGET=$(ubus call system board | jsonfilter -e '@.release.target' | cut -d '/' -f 2)
    VERSION=$(ubus call system board | jsonfilter -e '@.release.version')
    PKGPOSTFIX_BASE="_v${VERSION}_${PKGARCH}_${TARGET}_${SUBTARGET}"
    BASE_URL="https://github.com/Slava-Shchipunov/awg-openwrt/releases/download/"

    detect_awg_version

    if [ "$AWG_VERSION" = "2.0" ]; then
        LUCI_PACKAGE_NAME="luci-proto-amneziawg"
    else
        LUCI_PACKAGE_NAME="luci-app-amneziawg"
    fi

    printf "\033[32;1mDetected AmneziaWG protocol version: $AWG_VERSION\033[0m\n"
    printf "\033[32;1mPackage manager: $PKG_MANAGER (.$PKG_EXT)\033[0m\n"

    AWG_DIR="/tmp/amneziawg"
    mkdir -p "$AWG_DIR"

    if is_pkg_installed "kmod-amneziawg"; then
        echo "kmod-amneziawg already installed"
    else
        KMOD_AMNEZIAWG_FILENAME=$(download_package "kmod-amneziawg" "$PKGPOSTFIX_BASE" "$AWG_DIR" "${BASE_URL}v${VERSION}/")
        if [ $? -eq 0 ]; then
            echo "kmod-amneziawg downloaded successfully"
        else
            echo "Error downloading kmod-amneziawg. Install manually and re-run the script"
            exit 1
        fi

        install_local_pkg "$AWG_DIR/$KMOD_AMNEZIAWG_FILENAME" || {
            echo "Error installing kmod-amneziawg"
            exit 1
        }
        echo "kmod-amneziawg installed successfully"
    fi

    if is_pkg_installed "amneziawg-tools"; then
        echo "amneziawg-tools already installed"
    else
        AMNEZIAWG_TOOLS_FILENAME=$(download_package "amneziawg-tools" "$PKGPOSTFIX_BASE" "$AWG_DIR" "${BASE_URL}v${VERSION}/")
        if [ $? -eq 0 ]; then
            echo "amneziawg-tools downloaded successfully"
        else
            echo "Error downloading amneziawg-tools. Install manually and re-run the script"
            exit 1
        fi

        install_local_pkg "$AWG_DIR/$AMNEZIAWG_TOOLS_FILENAME" || {
            echo "Error installing amneziawg-tools"
            exit 1
        }
        echo "amneziawg-tools installed successfully"
    fi

    if is_pkg_installed "luci-proto-amneziawg" || is_pkg_installed "luci-app-amneziawg"; then
        echo "$LUCI_PACKAGE_NAME already installed"
    else
        LUCI_AMNEZIAWG_FILENAME=$(download_package "$LUCI_PACKAGE_NAME" "$PKGPOSTFIX_BASE" "$AWG_DIR" "${BASE_URL}v${VERSION}/")
        if [ $? -eq 0 ]; then
            echo "$LUCI_PACKAGE_NAME downloaded successfully"
        else
            echo "Error downloading $LUCI_PACKAGE_NAME. Install manually and re-run the script"
            exit 1
        fi

        install_local_pkg "$AWG_DIR/$LUCI_AMNEZIAWG_FILENAME" || {
            echo "Error installing $LUCI_PACKAGE_NAME"
            exit 1
        }
        echo "$LUCI_PACKAGE_NAME installed successfully"
    fi

    DISK=$(df -m / | awk 'NR==2{ print $2 }')
    if [ "$AWG_VERSION" = "2.0" ]; then
        if [ -n "$DISK" ] && [ "$DISK" -lt 32 ]; then
            printf "\033[33;1mSkipping Russian LuCI pack on low-flash device.\033[0m\n"
        else
            printf "\033[32;1mInstall Russian LuCI localization? (y/n) [n]: \033[0m"
            read -r INSTALL_RU_LANG
            INSTALL_RU_LANG=${INSTALL_RU_LANG:-n}

            if [ "$INSTALL_RU_LANG" = "y" ] || [ "$INSTALL_RU_LANG" = "Y" ]; then
                if is_pkg_installed "luci-i18n-amneziawg-ru"; then
                    echo "luci-i18n-amneziawg-ru already installed"
                else
                    LUCI_I18N_FILENAME=$(download_package "luci-i18n-amneziawg-ru" "$PKGPOSTFIX_BASE" "$AWG_DIR" "${BASE_URL}v${VERSION}/")
                    if [ $? -eq 0 ]; then
                        install_local_pkg "$AWG_DIR/$LUCI_I18N_FILENAME" && \
                            echo "luci-i18n-amneziawg-ru installed successfully" || \
                            echo "Warning: failed to install luci-i18n-amneziawg-ru (non-critical)"
                    else
                        echo "Warning: Russian localization not available for this platform (non-critical)"
                    fi
                fi
            fi
        fi
    fi

    rm -rf "$AWG_DIR"
}

# --- main ---

detect_package_manager

MODEL=$(cat /tmp/sysinfo/model 2>/dev/null)
. /etc/os-release
printf "\033[34;1mModel: $MODEL\033[0m\n"
printf "\033[34;1mVersion: $OPENWRT_RELEASE\033[0m\n"
printf "\033[34;1mPackage manager: $PKG_MANAGER\033[0m\n"

VERSION_ID=$(echo "$VERSION" | awk -F. '{print $1}')

if [ "$VERSION_ID" -ne 23 ] && [ "$VERSION_ID" -ne 24 ] && [ "$VERSION_ID" -ne 25 ]; then
    printf "\033[31;1mScript supports OpenWrt 23.05, 24.10 and 25.x\033[0m\n"
    echo "Older versions: https://github.com/itdoginfo/domain-routing-openwrt"
    exit 1
fi

detect_awg_version
printf "\033[34;1mAmneziaWG protocol: $AWG_VERSION\033[0m\n"

if [ "$AWG_VERSION" != "2.0" ]; then
    printf "\033[33;1mWarning: your OpenWrt build is below the AWG 2.0 package threshold.\033[0m\n"
    printf "\033[33;1mRecommended: OpenWrt >= 23.05.6 or >= 24.10.3 (or 25.x).\033[0m\n"
    printf "\033[33;1mContinuing with AWG 1.0 parameter set (no S3/S4/I1-I5).\033[0m\n"
fi

printf "\033[31;1mAll actions performed here cannot be rolled back automatically.\033[0m\n"

DISK=$(df -m / | awk 'NR==2{ print $2 }')
if [ -n "$DISK" ] && [ "$DISK" -lt 32 ]; then
    printf "\033[33;1mLow-flash device (~${DISK}MB). Tips: skip DNSCrypt/Stubby; avoid extra packages.\033[0m\n"
fi

# Sync time early — HTTPS/apk often fail with wrong clock
if command -v ntpd >/dev/null 2>&1; then
    ntpd -q -p ptbtime1.ptb.de 2>/dev/null || true
fi

check_repo

add_packages

add_tunnel

add_mark

add_zone

add_set

dnsmasqfull

dnsmasqconfdir

add_dns_resolver

add_getdomains

ensure_dnsmasq_service || true

printf "\033[32;1mRestart network (SSH may drop — reconnect in ~30s)\033[0m\n"
/etc/init.d/network restart

printf "\033[32;1mDone. Selective routing via AmneziaWG is configured.\033[0m\n"
printf "\033[32;1mCheck: ifstatus awg0 ; ls /tmp/dnsmasq.d/domains.lst\033[0m\n"
