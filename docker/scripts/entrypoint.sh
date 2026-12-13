#!/usr/bin/env bash
#
# Entry point of the image. The first argument is either the name of one of
# the driver scripts or any command to run.

set -e

SCRIPTS=/opt/scripts

if [ $# -eq 0 ]; then
  set -- help
fi

case "$1" in
  help|-h|--help) exec "$SCRIPTS/help.sh" ;;
esac

for script in help build profile optimize check bench report run_all; do
  if [ "$1" = "$script" ] || [ "$1" = "$script.sh" ]; then
    shift
    exec "$SCRIPTS/$script.sh" "$@"
  fi
done

# Anything else is executed as a command in the work directory.
exec "$@"
