# A two-address list whose first address is dead. $DEAD_IP is a container on the lab network whose firewall drops
# every packet to port 1521 without answering (a silent drop); $UNUSED_IP is on the lab subnet but nobody has it
# (ARP fails).
G='(ADDRESS=(PROTOCOL=TCP)(HOST=dbhost)(PORT=1521))'
D="(ADDRESS=(PROTOCOL=TCP)(HOST=$DEAD_IP)(PORT=1521))"
N="(ADDRESS=(PROTOCOL=TCP)(HOST=$UNUSED_IP)(PORT=1521))"
C='(CONNECT_DATA=(SERVICE_NAME=FREEPDB1))'
try dead_alone   "(DESCRIPTION=$D$C)"
try arp_alone    "(DESCRIPTION=$N$C)"
try dead_first   "(DESCRIPTION=(ADDRESS_LIST=$D$G)$C)"
try dead_tct3    "(DESCRIPTION=(TRANSPORT_CONNECT_TIMEOUT=3)(ADDRESS_LIST=$D$G)$C)"
try dead_ct5     "(DESCRIPTION=(CONNECT_TIMEOUT=5)(ADDRESS_LIST=$D$G)$C)"
try arp_first    "(DESCRIPTION=(ADDRESS_LIST=$N$G)$C)"
try retry        "(DESCRIPTION=(RETRY_COUNT=2)(RETRY_DELAY=1)(TRANSPORT_CONNECT_TIMEOUT=2)$D$C)"
