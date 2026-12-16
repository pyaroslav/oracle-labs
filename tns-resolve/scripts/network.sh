# One case per run: the driver changes the database side (listener, firewall) between runs.
case "$1" in
  up)       try up        //dbhost:1521/FREEPDB1 ;;
  port)     try port      //dbhost:1599/FREEPDB1 ;;
  nohost)   try nohost_ez //nosuchhost:1521/FREEPDB1
            try nohost    "(DESCRIPTION=(ADDRESS=(PROTOCOL=TCP)(HOST=nosuchhost)(PORT=1521))(CONNECT_DATA=(SERVICE_NAME=FREEPDB1)))" ;;
  *)        try "$1"      //dbhost:1521/FREEPDB1
            [ "$1" = drop ] && try drop_ct5 "//dbhost:1521/FREEPDB1?connect_timeout=5" ;;
esac
