*** Settings ***
Documentation       Shared certificate helpers: reading the certificate status
...                 document and checking certificate files on the target host.
...
...                 Keywords here run over SSH on the target, so they are safe
...                 for suites that hold the host clock far from real time
...                 (certificate rotation): the target's own clock matches the
...                 certificates it serves.

Resource            microshift-host.resource
Library             DataFormats.py


*** Keywords ***
Certificate Status
    [Documentation]    Return the parsed `microshift certs status` JSON document.
    ${stdout}=    Command Should Work    microshift certs status -o json
    ${document}=    Json Parse    ${stdout}
    RETURN    ${document}

Compute Date After Days
    [Documentation]    return system date after number of days elapsed from midnight tomorrow
    [Arguments]    ${number_of_days}    ${date_format}
    # Certificates are aligned to expire at midnight of the next day + validity
    ${future_date}=    Command Should Work    TZ=UTC date "+${date_format}" -d "tomorrow + ${number_of_days} day"
    RETURN    ${future_date}

Certs Should Expire On
    [Documentation]    verify if the certificate expires at given date.
    [Arguments]    ${cert_file}    ${cert_expected_date}
    ${expiration_date}=    Command Should Work
    ...    openssl x509 -noout -dates -in ${cert_file} | grep notAfter | cut -f2 -d'=' | awk '{printf ("%s %02d %d",$1,$2,$4)}'
    Should Be Equal As Strings    ${cert_expected_date}    ${expiration_date}

Certificate Should Be Valid For Current Time
    [Documentation]    Verify that certificate is valid for the current system time
    [Arguments]    ${cert_file}

    ${cert_not_before}=    Command Should Work
    ...    openssl x509 -noout -dates -in ${cert_file} | grep notBefore | cut -f2 -d'=' | xargs -I {} date -d "{}" +%s
    ${cert_not_after}=    Command Should Work
    ...    openssl x509 -noout -dates -in ${cert_file} | grep notAfter | cut -f2 -d'=' | xargs -I {} date -d "{}" +%s
    ${current_time}=    Command Should Work    date +%s
    Should Be True    ${cert_not_before} <= ${current_time}
    ...    msg=Certificate NotBefore (${cert_not_before}) is after current time (${current_time})
    Should Be True    ${current_time} <= ${cert_not_after}
    ...    msg=Certificate NotAfter (${cert_not_after}) is before current time (${current_time})

Get Cert Fingerprint
    [Documentation]    Return the SHA256 fingerprint of a certificate
    [Arguments]    ${cert_file}
    ${fingerprint}=    Command Should Work
    ...    openssl x509 -noout -fingerprint -sha256 -in ${cert_file}
    RETURN    ${fingerprint}
