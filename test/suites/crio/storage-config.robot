*** Settings ***
Documentation       Verify the running CRI-O daemon uses the expected storage configuration.

Resource            ../../resources/microshift-host.resource
Library             String

Suite Setup         Login MicroShift Host
Suite Teardown      Logout MicroShift Host


*** Test Cases ***
CRI-O Uses Overlay With Metacopy
    [Documentation]    Verify the active storage driver and mount options reported by CRI-O.
    ${status}=    Command Should Work    crio status config
    # Robocop already requires tomli on runners older than Python 3.11.
    ${toml}=    Evaluate    __import__("tomllib" if sys.version_info >= (3, 11) else "tomli")    modules=sys
    ${config}=    Evaluate    $toml.loads($status)["crio"]
    Should Be Equal    ${config}[storage_driver]    overlay
    ${options}=    Evaluate    $config.get("storage_option", [])
    ${mount_options}=    Evaluate
    ...    next((item.partition("=")[2] for item in reversed($options) if item.startswith("overlay.mountopt=")), "")
    ${flags}=    Split String    ${mount_options}    ,
    Should Contain    ${flags}    metacopy=on    CRI-O storage options did not enable metacopy: ${options}
