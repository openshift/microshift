#!/bin/bash

# Sourced from scenario.sh and uses functions defined there.

export SKIP_GREENBOOT=true

scenario_create_vms() {
    prepare_rpm_kickstart host1 "9.8"
    launch_vm rhel98-installer
    if [[ "$(get_vm_property host1 rpm_kickstart)" != "true" ]]; then
        configure_rpm_scenario host1 "9.8"
    fi
}

scenario_remove_vms() {
    remove_vm host1
}

scenario_run_tests() {
    run_tests host1 suites/standard2/
}
