#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
# All rights reserved.

# =============================================================================
# Host Setup Script
#
# This script provides two installation modes:
# - Standard: Baseline graphics/media/compute/tools setup
# - Virtualization: Standard + Graphics SR-IOV virtualization setup
# =============================================================================

set -euo pipefail

# Script directory for relative path resolution
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Proxy URL for network operations (optional)
PROXY_URL=""

# Optional SR-IOV configuration override for virtualization mode.
# When empty, setup-SRIOV-advance.sh auto-detects the environment.
SRIOV_CONFIG=""
AUTOMATED_MODE=false
PACKAGE_SOURCE="edge"
PACKAGE_SOURCE_EXPLICIT=false
SKIP_DKMS_HOOKS=false
DKMS_HOOK_BACKUPS=()

# Color codes for output
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly BOLD='\033[1m'
readonly NC='\033[0m'

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

log() {
    local level="$1"
    shift
    local message="$*"

    case "$level" in
        "INFO")  echo -e "${BLUE}[INFO ]${NC} $message" ;;
        "WARN")  echo -e "${YELLOW}[WARN ]${NC} $message" ;;
        "ERROR") echo -e "${RED}[ERROR]${NC} $message" ;;
        "SUCCESS") echo -e "${GREEN}[SUCCESS]${NC} $message" ;;
        "STEP")  echo -e "${BOLD}[STEP ]${NC} $message" ;;
    esac
}

show_usage() {
    echo "Usage: $0 {standard|standard-dkms|virtualization|virtualization-dkms} [--proxy URL] [--config CONFIG] [--automated] [--skip-dkms-hooks]"
    echo ""
    echo "Installation Modes:"
    echo "  standard              - Install baseline Intel Graphics, Media, Compute and Display  packages"
    echo "  standard-dkms         - Install baseline packages with DKMS-based kernel module support"
    echo "  virtualization        - Install baseline packages plus Graphics SR-IOV virtualization components (QEMU, SPICE, Mutter)"
    echo "  virtualization-dkms   - Install baseline packages plus Graphics SR-IOV virtualization components (QEMU, SPICE, Mutter) with DKMS-based kernel module support"
    echo ""
    echo "Options:"
    echo "  --proxy URL    - Optional proxy server URL (e.g., http://proxy.example.com:911)"
    echo "  --config TYPE  - Optional SR-IOV config override for virtualization mode"
    echo "                    Valid: sriov_i915 | sriov_xe | baremetal"
    echo "  --automated    - Run non-interactively and skip reboot prompt handling"
    echo "  --skip-dkms-hooks - Temporarily disable kernel DKMS hooks during kernel install (rerun helper for non-DKMS modes)"
    echo "  --edge         - Use Intel Edge package sources from external (default for any user)"
    echo ""
    echo "Examples:"
    echo "  $0 standard                                           # Baseline installation"
    echo "  $0 standard-dkms                                      # Baseline installation with DKMS support"
    echo "  $0 virtualization                                     # Virtualization packages + auto-detect SR-IOV config"
    echo "  $0 virtualization-dkms                                # Virtualization packages with DKMS support + auto-detect SR-IOV config"
    echo "  $0 standard --proxy http://proxy.example.com          # With proxy server"
    echo "  $0 standard-dkms --proxy http://proxy.example.com     # With proxy server and DKMS support"
    echo "  $0 virtualization --config baremetal                  # Force baremetal config"
    echo "  $0 virtualization --config sriov_xe                   # Force guest SR-IOV Xe config"
    echo "  $0 virtualization --automated                         # Non-interactive guest provisioning"
    echo "  $0 virtualization --skip-dkms-hooks                   # Rerun without DKMS auto-hook during kernel install"
    echo "  $0 virtualization-dkms --config baremetal             # Virtualization packages with DKMS support and forced baremetal config"
    echo "  $0 virtualization-dkms --config sriov_xe              # Virtualization packages with DKMS support and forced SR-IOV Xe config"
    echo "  $0 virtualization-dkms --automated                    # Virtualization packages with DKMS support and non-interactive guest provisioning"
}

run_script() {
    local script_path="$1"
    shift  # Remove first argument, remaining args will be passed to the script
    local script_name
    script_name="$(basename "$script_path")"

    if [[ ! -f "$script_path" ]]; then
        log "ERROR" "Script not found: $script_path"
        return 1
    fi

    if [[ ! -x "$script_path" ]]; then
        log "INFO" "Making $script_name executable..."
        chmod +x "$script_path"
    fi

    log "STEP" "Running $script_name..."
    if "$script_path" "$@"; then
        log "SUCCESS" "$script_name completed successfully"
        return 0
    else
        log "ERROR" "$script_name failed with exit code $?"
        return 1
    fi
}

persist_env_vars_to_etc_environment() {
    # Usage: persist_env_vars_to_etc_environment KEY1 VALUE1 [KEY2 VALUE2 ...]
    # Replaces (or appends) KEY=VALUE lines in /etc/environment via a
    # filter-and-atomic-rename, instead of `sed -i` string interpolation,
    # so values containing sed-special characters (|, &, \) can never
    # corrupt the file or break the substitution.
    local env_file="/etc/environment"
    local tmp_file

    tmp_file="$(mktemp "${env_file}.XXXXXX")" || {
        log "ERROR" "Failed to create temp file for $env_file update"
        return 1
    }

    if [[ -f "$env_file" ]]; then
        cp -p "$env_file" "$tmp_file" || {
            log "ERROR" "Failed to stage $env_file for update"
            rm -f "$tmp_file"
            return 1
        }
    fi

    local key value
    while [[ $# -gt 0 ]]; do
        key="$1"
        value="$2"
        shift 2

        if grep -q "^${key}=" "$tmp_file" 2>/dev/null; then
            # grep -v exits 1 (not an error here) when every remaining line
            # matched and got filtered out, e.g. the file only contained
            # this key; `|| true` keeps that from tripping `set -e`.
            grep -v "^${key}=" "$tmp_file" > "${tmp_file}.filtered" || true
            mv "${tmp_file}.filtered" "$tmp_file"
        fi
        echo "${key}=${value}" >> "$tmp_file"
    done

    chmod 644 "$tmp_file"
    mv "$tmp_file" "$env_file"
}

disable_dkms_kernel_hooks() {
    local hook
    local backup

    for hook in /etc/kernel/postinst.d/dkms /etc/kernel/header_postinst.d/dkms; do
        if [[ -f "$hook" ]]; then
            backup="${hook}.install-host-disabled.$$"
            mv "$hook" "$backup" || {
                log "ERROR" "Failed to disable DKMS hook: $hook"
                return 1
            }
            DKMS_HOOK_BACKUPS+=("${hook}::${backup}")
            log "INFO" "Temporarily disabled DKMS hook: $hook"
        fi
    done

    return 0
}

restore_dkms_kernel_hooks() {
    local entry
    local original
    local backup

    for entry in "${DKMS_HOOK_BACKUPS[@]:-}"; do
        original="${entry%%::*}"
        backup="${entry##*::}"
        if [[ -f "$backup" ]]; then
            mv "$backup" "$original" || {
                log "WARN" "Failed to restore DKMS hook: $original (backup: $backup)"
                continue
            }
            log "INFO" "Restored DKMS hook: $original"
        fi
    done

    DKMS_HOOK_BACKUPS=()
    return 0
}

install_OCL_packages() {
    log "STEP" "OpenCL components installation"

    local tmp_dir
    tmp_dir=$(mktemp -d) || {
        log "ERROR" "Failed to create temporary directory"
        return 1
    }
    log "INFO" "Downloading OpenCL packages to: $tmp_dir"

    # Intel Graphics Compiler (IGC) release: https://github.com/intel/intel-graphics-compiler/releases/tag/v2.41.5
    local igc_version="2.41.5"
    local igc_build="22716"
    # Compute Runtime (NEO) release: https://github.com/intel/compute-runtime/releases/tag/26.35.39758.10
    local compute_runtime_version="26.35.39758.10"

    local urls=(
        "https://github.com/intel/intel-graphics-compiler/releases/download/v${igc_version}/intel-igc-core-2_${igc_version}+${igc_build}_amd64.deb"
        "https://github.com/intel/intel-graphics-compiler/releases/download/v${igc_version}/intel-igc-opencl-2_${igc_version}+${igc_build}_amd64.deb"
        "https://github.com/intel/compute-runtime/releases/download/${compute_runtime_version}/intel-ocloc_${compute_runtime_version}-0_amd64.deb"
        "https://github.com/intel/compute-runtime/releases/download/${compute_runtime_version}/intel-opencl-icd_${compute_runtime_version}-0_amd64.deb"
        "https://github.com/intel/compute-runtime/releases/download/${compute_runtime_version}/libze-intel-gpu1_${compute_runtime_version}-0_amd64.deb"
    )

    # Pinned SHA256 checksums published by Intel for the exact versions above.
    # IGC sums: https://github.com/intel/intel-graphics-compiler/releases/tag/v2.41.5
    # Compute Runtime sums: https://github.com/intel/compute-runtime/releases/download/26.35.39758.10/ww35.sum
    # Every downloaded package is verified against these before installation
    # so a compromised/tampered download (e.g. MITM or mirror substitution)
    # is rejected instead of being installed as root.
    local -A expected_sha256=(
        ["intel-igc-core-2_${igc_version}+${igc_build}_amd64.deb"]="0a6e64a663ae65a0fa02d6912ae3b6b37cf85b90c21cc423fd9fef70aaf4f628"
        ["intel-igc-opencl-2_${igc_version}+${igc_build}_amd64.deb"]="779e1b9e88098eb25711e9a8f67c2752665bad22f134aa40ed5649f6e1b87058"
        ["intel-ocloc_${compute_runtime_version}-0_amd64.deb"]="c64bff586edf2bd9b49f3e4c9c2be25e05c43466e4dafa2a2c3948d498c736b7"
        ["intel-opencl-icd_${compute_runtime_version}-0_amd64.deb"]="61712caaddeba3d38e4f79e2a0fb23fea25596ca2d72c3144c6eea2331ec4301"
        ["libze-intel-gpu1_${compute_runtime_version}-0_amd64.deb"]="c19a641b953d55aebbf1d51bec364a84bf629f985e02fbbe6dc70224c0e88470"
    )

    local curl_opts=(-fsSL --retry 5 --retry-delay 10 --retry-all-errors)
    # corporate proxies do SSL inspection; set EDGE_CA_BUNDLE to a PEM CA bundle path to trust the proxy CA
    [[ -n "${EDGE_CA_BUNDLE:-}" ]] && curl_opts+=(--cacert "$EDGE_CA_BUNDLE")

    for url in "${urls[@]}"; do
        local filename
        filename="$(basename "$url")"

        local expected="${expected_sha256[$filename]:-}"
        if [[ -z "$expected" ]]; then
            log "ERROR" "No expected checksum recorded for $filename; refusing to download unverifiable package"
            rm -rf "$tmp_dir"
            return 1
        fi

        if ! curl "${curl_opts[@]}" -O --output-dir "$tmp_dir" "$url"; then
            log "ERROR" "Failed to download: $url"
            rm -rf "$tmp_dir"
            return 1
        fi

        local actual
        actual="$(sha256sum "$tmp_dir/$filename" | awk '{print $1}')"
        if [[ "$actual" != "$expected" ]]; then
            log "ERROR" "Checksum mismatch for $filename (expected $expected, got $actual)"
            rm -rf "$tmp_dir"
            return 1
        fi
        log "INFO" "Checksum verified for $filename"
    done

    log "INFO" "Installing OpenCL packages..."
    if ! dpkg -i "$tmp_dir"/*.deb; then
        log "ERROR" "Failed to install OpenCL packages"
        rm -rf "$tmp_dir"
        return 1
    fi

    rm -rf "$tmp_dir"
    log "SUCCESS" "OpenCL packages installed and temporary files removed"
}

run_baseline_setup() {
    # Run baremetal setup
    run_script "$SCRIPT_DIR/components/setup-baremetal.sh" --edge --skip-PPA || {
        log "ERROR" "Baseline graphics/media/compute/tools setup failed"
        return 1
    }

    # Install Compute Runtime and related components
    install_OCL_packages || {
        log "ERROR" "OpenCL components installation failed"
        return 1
    }
}

run_standard_setup() {
    local package_source="${1:-edge}"

    log "STEP" "Starting Standard Installation Mode"
    echo ""

    run_baseline_setup "$package_source" || return 1

    echo ""
    log "SUCCESS" "Standard installation completed successfully (baseline graphics/media/compute/tools)!"
}

run_standard_dkms_setup() {
    local package_source="${1:-edge}"

    log "STEP" "Starting Standard DKMS Installation Mode"
    echo ""

    run_baseline_setup "$package_source" || return 1

    run_script "$SCRIPT_DIR/components/setup-dkms.sh" || {
        log "ERROR" "DKMS setup failed"
        return 1
    }

    echo ""
    log "SUCCESS" "Standard DKMS installation completed successfully (baseline + DKMS build)!"
}

run_sriov_setup() {
    local sriov_script="$SCRIPT_DIR/components/setup-SRIOV-advance.sh"
    local sriov_args=()

    if [[ -n "$SRIOV_CONFIG" ]]; then
        sriov_args=("--config" "$SRIOV_CONFIG")
        log "STEP" "Running SRIOV setup with config override: $SRIOV_CONFIG"
    else
        log "STEP" "Running SRIOV setup with auto-detected configuration"
    fi

    if [[ "$AUTOMATED_MODE" == true ]]; then
        sriov_args+=("--automated")
    fi

    sriov_args+=("--edge")

    if [[ -n "$PROXY_URL" ]]; then
        sriov_args+=("--proxy" "$PROXY_URL")
    fi

    run_script "$sriov_script" "${sriov_args[@]}" || {
        log "ERROR" "SRIOV setup failed"
        return 1
    }
}

run_virtualization_setup() {
    local package_source="${1:-edge}"

    log "STEP" "Starting Virtualization Installation Mode"
    echo ""

    run_baseline_setup "$package_source" || return 1

    echo ""

    run_sriov_setup "$package_source" || return 1

    echo ""
    log "SUCCESS" "Virtualization installation completed successfully!"
}

run_virtualization_dkms_setup() {
    local package_source="${1:-edge}"

    log "STEP" "Starting Virtualization DKMS Installation Mode"
    echo ""

    run_baseline_setup "$package_source" || return 1

    run_script "$SCRIPT_DIR/components/setup-dkms.sh" || {
        log "ERROR" "DKMS setup failed"
        return 1
    }

    echo ""

    run_sriov_setup "$package_source" || return 1

    echo ""
    log "SUCCESS" "Virtualization DKMS installation completed successfully!"
}

# =============================================================================
# MAIN FUNCTION
# =============================================================================

main() {
    # Check if running as root (with sudo)
    if [[ $EUID -ne 0 ]]; then
        log "ERROR" "This script must be run with root privileges"
        log "INFO" "Please run with sudo: sudo $0 $*"
        exit 1
    fi

    # Check command line arguments
    if [[ $# -lt 1 ]]; then
        log "ERROR" "Invalid number of arguments"
        show_usage
        exit 1
    fi

    # Parse mode and optional flags
    local mode="$1"

    # Validate that mode is one of the valid modes
    case "$mode" in
        "standard"|"standard-dkms"|"virtualization"|"virtualization-dkms"|"help"|"-h"|"--help")
            # Valid mode, continue processing
            ;;
        *)
            log "ERROR" "Invalid or missing installation mode: $mode"
            show_usage
            exit 1
            ;;
    esac

    shift

    # Parse optional arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --proxy)
                if [[ -n "$2" && "$2" != --* ]]; then
                    if [[ ! "$2" =~ ^https?://[^[:space:]]+$ ]]; then
                        log "ERROR" "--proxy value must be a valid URL, e.g. http://proxy.example.com:911 (got: $2)"
                        show_usage
                        exit 1
                    fi
                    PROXY_URL="$2"
                    log "INFO" "Using proxy: $PROXY_URL"
                    shift 2
                else
                    log "ERROR" "--proxy requires a URL argument"
                    show_usage
                    exit 1
                fi
                ;;
            --config)
                if [[ -n "$2" && "$2" =~ ^(sriov_i915|sriov_xe|baremetal)$ ]]; then
                    SRIOV_CONFIG="$2"
                    log "INFO" "Using SRIOV config override: $SRIOV_CONFIG"
                    shift 2
                else
                    log "ERROR" "--config requires one of: sriov_i915, sriov_xe, baremetal"
                    show_usage
                    exit 1
                fi
                ;;
            --automated)
                AUTOMATED_MODE=true
                log "INFO" "Running in automated mode"
                shift
                ;;
            --skip-dkms-hooks)
                SKIP_DKMS_HOOKS=true
                log "INFO" "DKMS kernel hooks will be temporarily disabled during kernel install"
                shift
                ;;
            --edge)
                PACKAGE_SOURCE="edge"
                PACKAGE_SOURCE_EXPLICIT=true
                log "INFO" "Using Intel Edge package sources"
                shift
                ;;
            *)
                log "ERROR" "Unknown option: $1"
                show_usage
                exit 1
                ;;
        esac
    done

    if [[ "$PACKAGE_SOURCE" == "edge" && "$PACKAGE_SOURCE_EXPLICIT" == false ]]; then
        log "INFO" "No source flag specified; defaulting to Intel Edge package sources"
    fi

    if [[ "$SKIP_DKMS_HOOKS" == true && ( "$mode" == "standard-dkms" || "$mode" == "virtualization-dkms" ) ]]; then
        log "WARN" "--skip-dkms-hooks is ignored for DKMS modes"
        SKIP_DKMS_HOOKS=false
    fi

    local -a proxy_args=()
    local -a config_args=()

    if [[ -n "$PROXY_URL" ]]; then
        proxy_args=("--proxy" "$PROXY_URL")
    fi

    if [[ -n "$SRIOV_CONFIG" ]]; then
        config_args=("--config" "$SRIOV_CONFIG")
    fi

    if [[ "$mode" == "standard" || "$mode" == "virtualization" ]]; then
        if [[ "$SKIP_DKMS_HOOKS" != true ]]; then
            SKIP_DKMS_HOOKS=true
            log "INFO" "Auto-enabling DKMS hook bypass for non-DKMS mode: $mode"
        fi
    fi

    # Configure proxy for all child processes and system-wide via /etc/environment
    # so it persists across the installation and future commands.
    if [[ -n "$PROXY_URL" ]]; then
        # Export to current process and child processes
        export http_proxy="$PROXY_URL"
        export https_proxy="$PROXY_URL"
        export HTTP_PROXY="$PROXY_URL"
        export HTTPS_PROXY="$PROXY_URL"
        log "INFO" "Exported proxy to current session: $PROXY_URL"

        # Persist to /etc/environment for system-wide availability.
        # Credentials embedded in the proxy URL (user:pass@host) are kept
        # in the live session exports above (needed functionally for this
        # run) but stripped from the persisted copy, since /etc/environment
        # is world-readable (644) and would otherwise leak them to every
        # local user on the box.
        local proxy_url_for_file="$PROXY_URL"
        if [[ "$PROXY_URL" =~ ^([a-zA-Z][a-zA-Z0-9+.-]*://).*@([^@[:space:]]+)$ ]]; then
            proxy_url_for_file="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
            log "WARN" "Proxy URL contains embedded credentials; persisting a credential-stripped value to /etc/environment (world-readable). Full credentials remain active for this session only."
        fi

        log "INFO" "Persisting proxy to /etc/environment..."
        persist_env_vars_to_etc_environment \
            "http_proxy" "$proxy_url_for_file" \
            "https_proxy" "$proxy_url_for_file" || {
            log "ERROR" "Failed to persist proxy settings to /etc/environment"
            return 1
        }

        log "SUCCESS" "Proxy persisted to /etc/environment for system-wide use"
    fi

   if [[ "$SKIP_DKMS_HOOKS" == true ]]; then
        # Guard against the hooks being left disabled if the script is
        # interrupted (e.g. Ctrl-C) or exits unexpectedly while this window
        # is open. Cleared once restored explicitly below.
        trap 'restore_dkms_kernel_hooks' EXIT
        disable_dkms_kernel_hooks || {
            log "ERROR" "Failed to disable DKMS kernel hooks"
            return 1
        }
    fi

    # Run prerequisites setup
    if ! run_script "$SCRIPT_DIR/env-setup/setup-prerequisites.sh" "$PACKAGE_SOURCE" "${proxy_args[@]}" "${config_args[@]}"; then
        if [[ "$SKIP_DKMS_HOOKS" == true ]]; then
            restore_dkms_kernel_hooks
            trap - EXIT
        fi
        log "ERROR" "Prerequisites setup failed"
        return 1
    fi

    if [[ "$SKIP_DKMS_HOOKS" == true ]]; then
        restore_dkms_kernel_hooks
        trap - EXIT
    fi

    case "$mode" in
        "standard")
            run_standard_setup "$PACKAGE_SOURCE"
            ;;
        "standard-dkms")
            run_standard_dkms_setup "$PACKAGE_SOURCE"
            ;;
        "virtualization")
            run_virtualization_setup "$PACKAGE_SOURCE"
            ;;
        "virtualization-dkms")
            run_virtualization_dkms_setup "$PACKAGE_SOURCE"
            ;;
        "help"|"-h"|"--help")
            show_usage
            exit 0
            ;;
        *)
            log "ERROR" "Invalid mode: $mode"
            show_usage
            exit 1
            ;;
    esac
}

# =============================================================================
# SCRIPT ENTRY POINT
# =============================================================================

main "$@"
