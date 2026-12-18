/*[[
  show pipes(dbms_pipe) info relative to 'pipe get' event.
  Possible reasons:
  1. pipe writer and reader are not of the same RAC node
  2. refresh mv in restricted session mode or job_queue_processes=0
  3. refresh mv hang on index rebuild, in this case, set events '10992 trace name context forever, level 1'
]]*/
COL waited FOR smhd2
COL p1raw NOPRINT
WITH kglob AS
 (SELECT /*+materialize*/ *
  FROM   TABLE(GV$(CURSOR (
         SELECT inst_id inst_id, addr,
                x$kglob.kglobt17 owner,
                decode(x$kglob.kglobt00, 1, 'PRIVATE', 'PUBLIC') type,
                kglnaobj name,
                kglhdexc execs,
                kglhdlkc locks,
                kglobpc0 pins,
                x$kglob.kglobhs0 + x$kglob.kglobhs1 + x$kglob.kglobhs2 + x$kglob.kglobhs3
                + x$kglob.kglobhs4 + x$kglob.kglobhs5 + x$kglob.kglobhs6 pipe_size,
                kglhdadr handle, kglhdobj
         FROM   x$kglob
         WHERE  kglhdnsp = 7
         AND    kglobsta <> 0
         AND    bitand(kglhdflg, 4194304) = 0)))),
sess AS
 (SELECT /*+materialize*/
         b.inst_id req_inst, b.sid, b.p1raw, b.module, b.action, b.last_call_et waited,
         (SELECT c.program_id || '#' || c.program_line#
          FROM   gv$sqlarea c
          WHERE  c.inst_id = b.inst_id
          AND    c.sql_id = b.sql_id
          AND    rownum = 1) program,
         (SELECT substr(regexp_replace(c.sql_text, '\s+', ' '), 1, 300)
          FROM   gv$sqlarea c
          WHERE  c.inst_id = b.inst_id
          AND    c.sql_id = b.sql_id
          AND    rownum = 1) sql_text
  FROM   gv$session b
  WHERE  b.event = 'pipe get')
SELECT DISTINCT a.*, decode(c.p1raw, a.handle, 'Y') is_wait, c.*
FROM   kglob a, sess c
WHERE  c.req_inst(+) = a.inst_id
AND    c.p1raw(+)   = a.handle
ORDER BY a.name, c.p1raw;
