case "$(cat /run/sb-fixture/mode)" in
  pass)
    sha256sum < "$CREDENTIALS_DIRECTORY/token" | cut -c1-16 > credential-sha
    if cat /etc/sb-token > /dev/null 2>&1; then echo readable; else echo denied; fi > direct-read
    nix-store --query --requisites /run/current-system | wc -l > requisites
    systemd-analyze security --no-pager sb-listener.service | grep 'Overall exposure' > score
    echo "new=0" > summary.txt
    exit 0 ;;
  fail)
    # shellcheck disable=SC2016
    printf 'new=1 CVE-2099-0001 $(touch /tmp/pwned) \033[31m<b>`id`\n' > summary.txt
    exit 1 ;;
  symlink) ln -s /etc/sb-secret summary.txt; exit 1 ;;
  fifo) mkfifo summary.txt; exit 1 ;;
  sleep) sleep 600 ;;
  short) sleep 5; echo "new=0" > summary.txt; exit 0 ;;
  rc75) exit 75 ;;
esac
