#!/bin/bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd -P)"
printf '\nWakeBar • удаление системного помощника\n\n'
read -r -p 'Остановить помощник, восстановить исходные настройки и убрать его пробуждения? [y/N]: ' ans
case "$ans" in y|Y|yes|YES|д|Д|да|Да) ;; *) echo 'Отменено.'; exit 0;; esac
sudo /bin/bash "$DIR/uninstall-helper.sh"
printf '\nГотово. Отключите автозапуск WakeBar в меню настроек перед удалением приложения.\n'
