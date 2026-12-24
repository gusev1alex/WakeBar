#!/bin/bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd -P)"
UID_OWNER="$(/usr/bin/id -u)"
if [[ "$UID_OWNER" == 0 ]]; then echo 'Запустите установку от обычного пользователя, не root.'; exit 1; fi
printf '\nWakeBar • установка системного помощника\n\n'
printf 'Помощник будет работать через launchd и сможет изменять только режимы сна и разовые пробуждения. Для установки macOS запросит пароль администратора.\n'
read -r -p 'Продолжить? [y/N]: ' ans
case "$ans" in y|Y|yes|YES|д|Д|да|Да) ;; *) echo 'Отменено.'; exit 0;; esac
sudo /bin/bash "$DIR/install-helper.sh" "$DIR/../MacOS/wakebarctl" "$UID_OWNER"
printf '\nГотово. Меню WakeBar обновит состояние автоматически.\n'
