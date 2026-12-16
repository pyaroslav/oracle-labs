# Which tnsnames.ora does the client read? The same alias LAB is planted in several places, each copy pointing at a
# service named after its file, and tnsping reports which one it resolved.
reset_files; entry LAB FROM_ORACLE_HOME >> "$OHA/tnsnames.ora";                          resolved oh       LAB
reset_files; entry LAB FROM_CWD > /tmp/cwd/tnsnames.ora;                                 resolved cwd      LAB
                                                                                         try      cwd_connect LAB
reset_files; entry LAB FROM_ORACLE_HOME >> "$OHA/tnsnames.ora"; entry LAB FROM_TNS_ADMIN > /tmp/ta/tnsnames.ora
  export TNS_ADMIN=/tmp/ta;                                                              resolved ta_wins  LAB
reset_files; entry LAB FROM_ORACLE_HOME >> "$OHA/tnsnames.ora"; entry OTHER FROM_TNS_ADMIN > /tmp/ta/tnsnames.ora
  export TNS_ADMIN=/tmp/ta;                                                              try      ta_hides LAB
reset_files; entry LAB FROM_ORACLE_HOME >> "$OHA/tnsnames.ora"; export TNS_ADMIN=/tmp/ta; resolved ta_empty LAB
reset_files; entry LAB FROM_ORACLE_HOME >> "$OHA/tnsnames.ora"; entry LAB FROM_TNS_ADMIN > /tmp/ta/tnsnames.ora
  entry LAB FROM_HOME_DOTFILE > "$HOME/.tnsnames.ora"; export TNS_ADMIN=/tmp/ta;         resolved dot_wins LAB
reset_files; entry LAB FROM_ORACLE_HOME >> "$OHA/tnsnames.ora"; entry OTHER FROM_HOME_DOTFILE > "$HOME/.tnsnames.ora"
                                                                                         resolved dot_merge LAB
reset_files; entry OTHER FROM_TNS_ADMIN > /tmp/ta/tnsnames.ora; entry X FROM_HOME_DOTFILE > "$HOME/.tnsnames.ora"
  export TNS_ADMIN=/tmp/ta;                                                              try      two_files LAB
reset_files; entry LAB FROM_TNS_ADMIN > /tmp/ta/tnsnames.ora; export TNS_ADMIN=/tmp/ta
  echo "CASE|sqlnet_fallback|0|$(tnsping LAB 2>&1 | grep -A1 'Used parameter files' | tail -1)"
