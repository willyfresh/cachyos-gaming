#!/bin/sh
# sudo -A askpass. A dialog, not a terminal, because a kitty window
# on this desktop is easy to miss.
exec zenity --modal --password \
  --title="Grok Bot password" \
  --width=480 \
  --text="Type your password in this box. It removes the extra Grok Bot tray icon."
