savedcmd_honor_ec_fan.mod := printf '%s\n'   honor_ec_fan.o | awk '!x[$$0]++ { print("./"$$0) }' > honor_ec_fan.mod
