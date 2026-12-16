# The alias is in the file, and the client still says it can't find it.
reset_files; echo "LAB = $GOOD" >> "$OHA/tnsnames.ora";                       try baseline   LAB
reset_files;                                                                   try typo       LABB
reset_files; echo " LAB = $GOOD" >> "$OHA/tnsnames.ora";                      try space      LAB
reset_files; printf '\tLAB = %s\n' "$GOOD" >> "$OHA/tnsnames.ora";            try tab        LAB
reset_files; { printf '\xef\xbb\xbf'; echo "LAB = $GOOD"; } > "$OHA/tnsnames.ora"; try bom_first LAB
reset_files; { printf '\xef\xbb\xbf'; echo "FIRST = $GOOD"; echo "LAB = $GOOD"; } > "$OHA/tnsnames.ora"; try bom_second LAB
reset_files; printf 'LAB = %s\r\n' "$GOOD" >> "$OHA/tnsnames.ora";           try crlf       LAB
reset_files; { echo "BROKEN = ${GOOD%)}"; echo "LAB = $GOOD"; } > "$OHA/tnsnames.ora"; try broken_above LAB
reset_files; { echo "LAB = $(echo "$GOOD" | sed 's/FREEPDB1/NO_SUCH_SVC/')"; echo "LAB = $GOOD"; } > "$OHA/tnsnames.ora"; try duplicate LAB
reset_files; echo "LAB = $GOOD" >> "$OHA/tnsnames.ora"; echo "NAMES.DEFAULT_DOMAIN = corp.example.com" >> "$OHA/sqlnet.ora"
                                                                               try domain     LAB
reset_files; echo "LAB.corp.example.com = $GOOD" >> "$OHA/tnsnames.ora"; echo "NAMES.DEFAULT_DOMAIN = corp.example.com" >> "$OHA/sqlnet.ora"
                                                                               try domain_fix LAB
reset_files; echo "LAB = $GOOD" >> "$OHA/tnsnames.ora";                       try at_pw      LAB 'system/Lab@Passw0rd1'
reset_files; echo "LAB = $GOOD" >> "$OHA/tnsnames.ora";                       try at_pw_quoted LAB 'system/"Lab@Passw0rd1"'
reset_files;                                                                   try ez_on      //dbhost:1521/FREEPDB1
reset_files; sed -i 's/^NAMES.DIRECTORY_PATH.*/NAMES.DIRECTORY_PATH = (TNSNAMES)/' "$OHA/sqlnet.ora"; try ez_off //dbhost:1521/FREEPDB1
reset_files; echo "LAB = $GOOD" >> "$OHA/tnsnames.ora"; sed -i 's/^NAMES.DIRECTORY_PATH.*/NAMES.DIRECTORY_PATH = (EZCONNECT)/' "$OHA/sqlnet.ora"; try tns_off LAB
