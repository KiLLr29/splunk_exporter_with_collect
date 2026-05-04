#!/usr/bin/env bash
set -euo pipefail

### ========= НАСТРОЙКИ =========
SPLUNK_HOST="https://127.0.0.1:8089"
USERNAME="administrator"
PASSWORD="password"

# app context, в котором доступен dbxoutput
APP="splunk_app_db_connect"

# DB Connect connection/table
DBX_CONNECTION="pg_prod-is-supd-db_supd_dailysearches"
DBX_TABLE="search"

# Если 1 — продолжать со следующим днём даже при ошибке
CONTINUE_ON_ERROR=0

# Интервал опроса статуса job
POLL_SECONDS=30
### ============================

# Прошлый календарный месяц
#MONTH_START=$(date -d "$(date +%Y-%m-01) -1 month" +%F)
#MONTH_END=$(date -d "$(date +%Y-%m-01)" +%F)
MONTH_START=2026-04-01
MONTH_END=2026-04-21



echo "Выгрузка за период:"
echo "  start = ${MONTH_START}"
echo "  end   = ${MONTH_END}"
echo

current_day="${MONTH_START}"

while [[ "${current_day}" < "${MONTH_END}" ]]; do
    next_day=$(date -d "${current_day} +1 day" +%F)

    # Формат MM/DD/YYYY
    earliest=$(date -d "${current_day}" +%m/%d/%Y):00:00:00
    latest=$(date -d "${next_day}" +%m/%d/%Y):00:00:00

    echo "============================================================"
    echo "Запуск за день: ${current_day}"
    echo "earliest=${earliest}"
    echo "latest=${latest}"

    SEARCH=$(cat <<EOF
search index=prod-*-sig-nginx NOT index=prod-ext-sig-nginx NOT 127.0.0.1:80 SIG_AirshopRQ earliest="${earliest}" latest="${latest}"
| eval AK=upper(mvindex(split(index,"-"),1))
| bin _time span=1d
| stats dc(sig_sessionid) as cnt by _time AK
| eval time=strftime(_time,"%Y-%m-%d %H:%M:%S")
| eval ak_dtime=time . "|" . AK
| table ak_dtime cnt AK time
| dbxoutput output="${DBX_CONNECTION}"
EOF
)

    # Создаём search job
    CREATE_RESPONSE=$(curl -k -sS -u "${USERNAME}:${PASSWORD}" \
        "${SPLUNK_HOST}/servicesNS/${USERNAME}/${APP}/search/jobs" \
        --data-urlencode search="${SEARCH}" \
        --data exec_mode=normal \
        --data output_mode=json)

    SID=$(echo "${CREATE_RESPONSE}" | sed -n 's/.*"sid":"\([^"]*\)".*/\1/p')

    if [[ -z "${SID}" ]]; then
        echo "Не удалось получить SID."
        echo "Ответ Splunk:"
        echo "${CREATE_RESPONSE}"
        if [[ "${CONTINUE_ON_ERROR}" -eq 1 ]]; then
            current_day="${next_day}"
            continue
        else
            exit 1
        fi
    fi

    echo "SID=${SID}"
    echo "Ожидание завершения..."

    while true; do
        STATUS_RESPONSE=$(curl -k -sS -u "${USERNAME}:${PASSWORD}" \
            "${SPLUNK_HOST}/servicesNS/${USERNAME}/${APP}/search/jobs/${SID}" \
            --data output_mode=json)

        DISPATCH_STATE=$(echo "${STATUS_RESPONSE}" | sed -n 's/.*"dispatchState":"\([^"]*\)".*/\1/p')
        IS_DONE=$(echo "${STATUS_RESPONSE}" | sed -n 's/.*"isDone":"\([^"]*\)".*/\1/p')
        DONE_PROGRESS=$(echo "${STATUS_RESPONSE}" | sed -n 's/.*"doneProgress":"\([^"]*\)".*/\1/p')
        RESULT_COUNT=$(echo "${STATUS_RESPONSE}" | sed -n 's/.*"resultCount":"\([^"]*\)".*/\1/p')
        EVENT_COUNT=$(echo "${STATUS_RESPONSE}" | sed -n 's/.*"eventCount":"\([^"]*\)".*/\1/p')
        RUN_DURATION=$(echo "${STATUS_RESPONSE}" | sed -n 's/.*"runDuration":"\([^"]*\)".*/\1/p')

        echo "state=${DISPATCH_STATE:-unknown} done=${IS_DONE:-?} progress=${DONE_PROGRESS:-?} results=${RESULT_COUNT:-?} events=${EVENT_COUNT:-?} run=${RUN_DURATION:-?}"

        if [[ "${IS_DONE}" == "1" || "${DISPATCH_STATE}" == "DONE" ]]; then
            break
        fi

        if [[ "${DISPATCH_STATE}" == "FAILED" ]]; then
            echo "Search job FAILED. SID=${SID}"
            break
        fi

        sleep "${POLL_SECONDS}"
    done

    FINAL_RESPONSE=$(curl -k -sS -u "${USERNAME}:${PASSWORD}" \
        "${SPLUNK_HOST}/servicesNS/${USERNAME}/${APP}/search/jobs/${SID}" \
        --data output_mode=json)

    FINAL_STATE=$(echo "${FINAL_RESPONSE}" | sed -n 's/.*"dispatchState":"\([^"]*\)".*/\1/p')
    FINAL_DONE=$(echo "${FINAL_RESPONSE}" | sed -n 's/.*"isDone":"\([^"]*\)".*/\1/p')
    FINAL_RESULTS=$(echo "${FINAL_RESPONSE}" | sed -n 's/.*"resultCount":"\([^"]*\)".*/\1/p')
    FINAL_EVENTS=$(echo "${FINAL_RESPONSE}" | sed -n 's/.*"eventCount":"\([^"]*\)".*/\1/p')
    FINAL_RUN=$(echo "${FINAL_RESPONSE}" | sed -n 's/.*"runDuration":"\([^"]*\)".*/\1/p')

    echo "Итог: state=${FINAL_STATE:-unknown} done=${FINAL_DONE:-?} results=${FINAL_RESULTS:-?} events=${FINAL_EVENTS:-?} run=${FINAL_RUN:-?}"

    if [[ "${FINAL_STATE}" != "DONE" && "${FINAL_DONE}" != "1" ]]; then
        echo "Job завершился неуспешно. SID=${SID}"
        echo "Проверь:"
        echo "  ${SPLUNK_HOST}/en-US/app/${APP}/search?sid=${SID}"
        echo "  /opt/splunk/var/run/splunk/dispatch/${SID}/search.log"

        if [[ "${CONTINUE_ON_ERROR}" -eq 1 ]]; then
            current_day="${next_day}"
            continue
        else
            exit 1
        fi
    fi

    echo "OK: ${current_day}"
    current_day="${next_day}"
    echo
done

echo "============================================================"
echo "Готово. Весь прошлый месяц обработан."
