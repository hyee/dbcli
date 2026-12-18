/*[[
  show pipes(dbms_pipe) info relative to 'pipe get' event.
  Possible reasons:
  1. pipe writer and reader are not of the same RAC node
  2. refresh mv in resstricted session mode or job_queue_processes=0
  3. refresh mv hang on index rebuild, in this case, set events '10992 trace name context forever, level 1'
]]*/
COL WAITED FOR smhd2
COL P1RAW NOPRINT
WITH kglob AS
 (SELECT /*+materialize*/*
  FROM   TABLE(gv$(CURSOR (
        SELECT inst_id inst_id, ADDR,
               X$KGLOB.KGLOBT17 OWNER,
               DECODE(X$KGLOB.KGLOBT00,1,'PRIVATE','PUBLIC') TYPE,
               KGLNAOBJ NAME,
               KGLHDEXC EXECS,
               KGLHDLKC LOCKS,
               KGLOBPC0 PINS,
               X$KGLOB.KGLOBHS0+X$KGLOB.KGLOBHS1+X$KGLOB.KGLOBHS2+X$KGLOB.KGLOBHS3+X$KGLOB.KGLOBHS4+X$KGLOB.KGLOBHS5+X$KGLOB.KGLOBHS6 PIPE_SIZE,
               KGLHDADR HANDLE, KGLHDOBJ
        FROM   x$kglob
        WHERE  "KGLHDNSP" = 7
        AND    "KGLOBSTA" <> 0
        AND    BITAND("KGLHDFLG", 4194304) = 0)))),
sess AS
 (SELECT /*+materialize*/
         b.inst_id req_inst,b.sid,b.p1raw, b.module, b.action, b.last_call_et WAITED, c.*
  FROM   gv$session b,
         XMLTABLE('/ROWSET/ROW'
                 PASSING(dbms_xmlgen.getxmltype('select c.PROGRAM_ID||''#''||c.PROGRAM_LINE#,substr(regexp_replace(sql_text,''\s+'','' ''),1,300) sql_text
                                                 from gv$sqlarea c where c.inst_id=' ||b.inst_id || ' and c.sql_id=''' || b.sql_id || ''''))
                 COLUMNS program  VARCHAR2(128),
                         sql_text VARCHAR2(300)) c
  WHERE  b.event = 'pipe get')
SELECT DISTINCT a.*,DECODE(a.addr, b.addr, 'Y') is_wait, c.*
FROM   kglob a, kglob b, sess c
WHERE  a.NAME    = b.NAME
AND    c.req_inst(+) = b.inst_id
AND    c.p1raw(+)    = b.HANDLE
ORDER BY a.NAME,c.p1raw;
