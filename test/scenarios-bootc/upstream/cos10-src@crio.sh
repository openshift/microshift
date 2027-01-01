#!/bin/bash

# Sourced from scenario.sh and uses functions defined there.

# Adapt the containers-common 6.0 configuration for the EL9-built CRI-O on
# CentOS Stream 10 before first boot so the storage and signature tests
# exercise a functional CRI-O configuration.
# shellcheck disable=SC2034  # used elsewhere
CRIO_CONFIG_COMPAT=true

scenario_create_vms() {
    prepare_kickstart host1 kickstart-bootc.ks.template cos10-bootc-source
    launch_vm centos10-bootc
}

scenario_remove_vms() {
    remove_vm host1
}

scenario_run_tests() {
    run_tests host1 suites/crio/
}
