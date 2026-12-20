/*[[Show tablespace usage, or per-file usage when a tablespace name is given. Usage: @@NAME [<tablespace_name>] [-cdb] [-xtable]

Sample Outputs:
===============
ORCL> ora tbs
    TABLESPACE_NAME  File(s)  MAX_SIZE FILE_SIZE HWM_SPACE USED_SPACE FREE_SPACE TOTAL_FREE USED(%)   MBPS    LATENCY  FSFI  LOCATION  ATTRS
    ---------------- ------- --------- --------- --------- ---------- ---------- ---------- ------- --------- ------- ------ -------- -------------------------------------------------
    TOTAL(Permanent) 4       128.00 GB   4.16 GB   3.02 GB    2.96 GB    1.20 GB  125.04 GB   2.31%   1.58 KB   280us 26.39% /u01
      SYSAUX         1        32.00 GB   1.92 GB   1.81 GB    1.77 GB  162.45 MB   30.23 GB   5.52% 835.38      250us 23.03% /u01     #1,BLOCK(8k),PRED(HOST)
      SYSTEM         1        32.00 GB   1.15 GB   1.15 GB    1.15 GB    3.08 MB   30.85 GB   3.59% 188.37            82.39% /u01     #0,BLOCK(8k),LMT,PRED(HOST)
      UNDOTBS1       1        32.00 GB   1.08 GB  54.00 MB   42.30 MB    1.04 GB   31.96 GB   0.13% 589.68      500us 54.61% /u01     #2,BLOCK(8k),UNDO(NOGUARANTEE),LMT,PRED(HOST)
      USERS          1        32.00 GB   5.00 MB   2.69 MB    2.73 MB    2.27 MB   32.00 GB   0.01%                   100.0% /u01     #4,BLOCK(8k),PRED(HOST)
    TOTAL(Temporary) 1        32.00 GB 538.00 MB 538.00 MB       0     538.00 MB   32.00 GB   0.00%                          /u01
      TEMP           1        32.00 GB 538.00 MB 538.00 MB       0     538.00 MB   32.00 GB   0.00%                          /u01     #3,BLOCK(8k),NOLOGGING,UNIFORM(1m),LMT,PRED(HOST)

ORCL> ora tbs SYSTEM
    TABLESPACE_NAME File(s) MAX_SIZE FILE_SIZE HWM_SPACE USED_SPACE FREE_SPACE TOTAL_FREE USED(%)   MBPS   LATENCY  FSFI   LOCATION                                            ATTRS
    --------------- ------- -------- --------- --------- ---------- ---------- ---------- ------- -------- ------- ------ ----------------------------------------- ---------------------------
    SYSTEM          1       32.00 GB   1.15 GB   1.15 GB    1.15 GB    3.08 MB   30.85 GB   3.59% 32.76        1ms 82.39% /u01                                      #0,BLOCK(8k),LMT,PRED(HOST)
                    #1      32.00 GB   1.15 GB   1.15 GB    1.15 GB    3.08 MB   30.85 GB   3.59% 32.76        1ms 82.39% /u01/app/oracle/oradata/ORCL/system01.dbf SYSTEM,NEXT(10m)

Notes:
- `set autohide col` hides columns that are null for every returned row (for example IOPS on an idle instance, or FSFI for temporary tablespaces and -xtable).
- -xtable reads X$KTTEFINFO instead of DBA_FREE_SPACE. It has no free-extent block_id, so HWM_SPACE falls back to file size and FSFI is left null.
- -cdb groups output by CON_ID; temporary tablespaces in PDBs use X$KTTEFINFO because V$TEMP_SPACE_HEADER is root-only.

    --[[
        @aggs   : 11.2={regexp_replace(listagg(loc,',') within group(order by loc),'([^,]+)(,\1)+','\1')} default={wmsys.wm_concat(DISTINCT loc)}
        &cid2   : default={null} cdb={con_id}
        &cid3   : default={sys_context('userenv','con_id')} cdb={c.con_id}
        &con    : default={dba_} cdb={cdb_}
        &tscid  : default={tablespace_name} cdb={tablespace_name,con_id}
        &filecid: default={file_id} cdb={file_id,con_id}
        &fmcon  : default={con_id=sys_context('userenv','con_id')} cdb={1=1}
        @attr11 : 11.2={} default={--}
        @v121   : 12.1={} default={--}
        @attr12 : 12.2={} default={--}
        @attr18 : 18.1={} default={--}
        @attr19 : 19.1={} default={--}
        &freespc: {
            default={select &cid2 con_id,1 flag,TABLESPACE_NAME,RELATIVE_FNO,BLOCK_ID block_id,BYTES bytes,BLOCKS blocks from &CON.FREE_SPACE}
            xtable={
                SELECT b.con_id,
                       2 flag,
                       b.name tablespace_name,
                       A.KTTEFINFOFNO RELATIVE_FNO,
                       null block_id,
                       (a.KTTEFINFOSIZE-a.KTTEFINFOUSP) * c.block_size BYTES,
                       a.KTTEFINFOSIZE-a.KTTEFINFOUSP blocks
                FROM   X$KTTEFINFO a, v$tablespace b, &con.tablespaces c
                WHERE  b.ts# = a.KTTEFINFOTSN
                AND    b.con_id = a.con_id
                AND    b.con_id = &cid3
                AND    b.name = c.tablespace_name
            }
        }
        &cdbtemps: {
            default={}
            cdb={
                UNION ALL
                SELECT b.name TABLESPACE_NAME,
                       f.file_id,
                       a.con_id,
                       (a.KTTEFINFOSIZE-a.KTTEFINFOUSP)*c.block_size FREE_BYTES,
                       0 blocksiz,
                       NULL,NULL,NULL,
                       DECODE(f.autoextensible,'YES',f.maxbytes,'NO',f.bytes) siz,
                       f.bytes space,
                       NULL hwm_block,
                       f.file_name,
                       regexp_substr(f.file_name, '^.[^\\/]+') loc,
                       'Temporary' IS_TEMP,
                       NULL,NULL,NULL,
                       TRIM(',' FROM REGEXP_REPLACE(
                          DECODE(f.STATUS,'AVAILABLE','',f.STATUS||',')||
                          'NEXT('||DECODE(f.AUTOEXTENSIBLE,'YES',TRIM(DBMS_XPLAN.FORMAT_SIZE2(f.INCREMENT_BY*f.BYTES/f.BLOCKS)),'0')||')'||
                          '',',+',',')) attrs
                FROM   X$KTTEFINFO a
                JOIN   v$tablespace b ON b.ts# = a.KTTEFINFOTSN AND b.con_id = a.con_id
                JOIN   cdb_tablespaces c ON c.con_id = b.con_id AND c.tablespace_name = b.name
                JOIN   cdb_temp_files f ON f.con_id = a.con_id AND f.tablespace_name = b.name AND f.relative_fno = a.KTTEFINFOFNO
                WHERE  c.contents = 'TEMPORARY'
                AND    a.con_id <> sys_context('userenv','con_id')
                AND    (:V1 IS NULL OR b.name = upper(:V1))
            }
        }
    --]]
]]*/
set printsize 1000
set autohide col
col MAX_SIZE format KMG
col FILE_SIZE format KMG
col USED_SPACE format KMG
col HWM_SPACE format KMG
col FREE_SPACE format KMG
col TOTAL_FREE,MBPS format KMG
col latency for usmhd0
col fid noprint
col "USED(%),FSFI" for pct2

SELECT &cid2,TABLESPACE_NAME,
       files "File(s)",
       siz "MAX_SIZE",
       SPACE "FILE_SIZE",
       HWM_SPACE "HWM_SPACE",
       SPACE - NVL(FREE_SPACE, 0) "USED_SPACE",
       FREE_SPACE "FREE_SPACE",
       siz+FREE_SPACE-space "TOTAL_FREE",
       ROUND((SPACE - NVL(FREE_SPACE, 0))/nullif(siz, 0),4) "USED(%)",
       IOPS,MBPS,latency,
       FSFI,
       g location,
       attrs
FROM (SELECT /*+opt_param('optimizer_dynamic_sampling' 11) NO_EXPAND_GSET_TO_UNION NO_MERGE OUTLINE_LEAF opt_param('_optimizer_filter_pushdown','false') use_hash(F T)*/
              &cid2,
              decode(grouping_id(TABLESPACE_NAME,file_id),0,null,3,'TOTAL('||IS_TEMP||')',nvl2(:V1,'','  ')||TABLESPACE_NAME) TABLESPACE_NAME,
              decode(grouping_id(file_id),0,'#'||file_id,''||count(1)) files,
              nvl(SUM(FREE_BYTES-6*blocksiz),0)  FREE_SPACE, --minus 6 end blocks
              round(sqrt(sum(m_blocks)/sum(s_blocks))/sqrt(sqrt(sum(c_blocks))),4) fsfi,
              sum(nvl(hwm_block*blocksiz,space)) HWM_SPACE,
              SUM(siz) siz,
              SUM(space) SPACE,
              NULLIF(ROUND(SUM(IOPS)),0) IOPS,
              NULLIF(SUM(MBPS*blocksiz),0) MBPS,
              NULLIF(round(1E4*SUM(latency)/nullif(SUM(IOPS),0)),0) latency,
              IS_TEMP,
              decode(grouping_id(file_id),0,max(file_name),&aggs) g,
              decode(grouping_id(TABLESPACE_NAME,file_id),0,MAX(F.ATTRS),1,MAX(T.ATTRS)) attrs
      FROM( SELECT a.*,row_number() over(partition by tablespace_name,loc order by 1) loc_seq
            FROM (
                SELECT /*+no_merge no_expand outline_leaf no_push_pred(a) use_hash(b a)
                         opt_param('_optimizer_sortmerge_join_enabled','false')
                         opt_param('optimizer_index_cost_adj' 1000)
                         opt_param('optimizer_adaptive_plans' 'false')
                         table_stats(SYS.X$KTFBFE SAMPLE BLOCKS=512)
                         table_stats(SYS.X$KTFBUE SAMPLE BLOCKS=512)
                         table_stats(SYS.SEG$ SAMPLE BLOCKS=1024)
                      */
                       TABLESPACE_NAME,FILE_ID,&cid2,
                       SUM(a.bytes) FREE_BYTES,
                       max(b.bytes/b.blocks) blocksiz,
                       max(CASE WHEN a.flag=1 THEN a.blocks END) m_blocks,
                       sum(CASE WHEN a.flag=1 THEN a.blocks END) s_blocks,
                       count(CASE WHEN a.flag=1 THEN a.blocks END) c_blocks,
                       max(greatest(b.maxbytes, b.bytes)) siz,
                       max(b.bytes) space,
                       max(case when a.block_id+a.blocks-1>=b.user_blocks then a.block_id end) hwm_block,
                       max(b.file_name) file_name,
                       max(decode(seq,1,regexp_substr(b.file_name, '^.[^\\/]+'))) loc,
                       'Permanent' IS_TEMP,
                       max(IOPS) IOPS,MAX(MBPS) MBPS,MAX(latency) latency,
                       MAX(TRIM(',' FROM REGEXP_REPLACE(
                          DECODE(STATUS,'AVAILABLE','',STATUS||',')||
                          DECODE(ONLINE_STATUS,'ONLINE','',ONLINE_STATUS||',')||
                          'NEXT('||DECODE(AUTOEXTENSIBLE,'YES',TRIM(DBMS_XPLAN.FORMAT_SIZE2(INCREMENT_BY*b.BYTES/b.BLOCKS)),'0')||')'||
                          '',',+',','))) attrs
                FROM   (&freespc) a
                RIGHT JOIN (select b.*,row_number() over(partition by TABLESPACE_NAME,regexp_substr(b.file_name, '^.[^\\/]+') order by 1) seq from &CON.DATA_FILES b) b
                USING (RELATIVE_FNO,&tscid)
                LEFT JOIN (select /*+no_merge*/
                                  file_id,&cid2 con_id,
                                  SUM((PHYSICAL_READS+PHYSICAL_WRITES)*60/INTSIZE_CSEC) IOPS,
                                  SUM((PHYSICAL_BLOCK_READS+PHYSICAL_BLOCK_WRITES)*60/INTSIZE_CSEC) MBPS,
                                  SUM(PHYSICAL_READS+PHYSICAL_WRITES)/nullif(SUM(PHYSICAL_READS*AVERAGE_READ_TIME*1E4+PHYSICAL_WRITES*AVERAGE_WRITE_TIME*1E4),0) latency
                           FROM   gv$filemetric
                           WHERE  &fmcon
                           GROUP  BY file_id,&cid2) c
                USING  (&filecid)
                WHERE  (:V1 IS NULL OR TABLESPACE_NAME=upper(:V1))
                GROUP  BY &cid2,TABLESPACE_NAME,FILE_ID
                UNION ALL
                SELECT /*+NO_EXPAND_GSET_TO_UNION no_expand outline_leaf use_hash(h p f)*/
                       TABLESPACE_NAME,
                       file_id,&cid2,
                       SUM((h.bytes_free + h.bytes_used) - nvl(p.bytes_used, 0)) FREE_BYTES,
                       0 blocksiz,null,null,null,
                       SUM(decode(f.autoextensible, 'YES', f.maxbytes, 'NO', f.bytes))  file_size,
                       SUM(h.bytes_free + h.bytes_used)  space_all,
                       null hwm_block,
                       max(f.file_name) file_name,
                       max(decode(seq,1,loc)) loc,
                       'Temporary',NULL,NULL,NULL,
                       MAX(TRIM(',' FROM REGEXP_REPLACE(
                          DECODE(STATUS,'AVAILABLE','',STATUS||',')||
                          'NEXT('||DECODE(AUTOEXTENSIBLE,'YES',TRIM(DBMS_XPLAN.FORMAT_SIZE2(INCREMENT_BY*f.BYTES/f.BLOCKS)),'0')||')'||
                          '',',+',','))) attrs
                FROM   (select distinct * from v$TEMP_SPACE_HEADER) h
                LEFT   JOIN (select distinct * from v$Temp_extent_pool) p
                USING  (file_id,&tscid)
                JOIN   (select a.*, regexp_substr(file_name, '^.[^\\/]+') loc,1 seq from &CON.temp_files a) f
                USING  (file_id,&tscid)
                WHERE  (:V1 IS NULL OR TABLESPACE_NAME=upper(:V1))
                GROUP  BY &cid2,tablespace_name,FILE_ID
                &cdbtemps) A) F
        JOIN (SELECT &cid2,TABLESPACE_NAME,
                     TRIM(',' FROM REGEXP_REPLACE(
                         (SELECT '#'||TS#||',' FROM v$tablespace WHERE name=tablespace_name and rownum<2)||
                         'BLOCK('||TRIM(DBMS_XPLAN.FORMAT_SIZE2(BLOCK_SIZE))||'),'||
                         DECODE(STATUS,'ONLINE','',STATUS||',')||
                         DECODE(CONTENTS,'UNDO','UNDO'||(decode(RETENTION,'NOT APPLY','','('||RETENTION||')'))||',')||
                         DECODE(LOGGING,'NOLOGGING','NOLOGGING,')||
                         DECODE(ALLOCATION_TYPE,'UNIFORM','UNIFORM('||TRIM(DBMS_XPLAN.FORMAT_SIZE2(NEXT_EXTENT))||'),')||
                         DECODE(SEGMENT_SPACE_MANAGEMENT,'MANUAL','LMT,')||
                         &attr11 DECODE(BIGFILE,'YES','BIGFILE,')||
                         &attr11 DECODE(ENCRYPTED,'YES','TDE,')||
                         &attr11 DECODE(PLUGGED_IN,'YES','PLUGIN,')||
                         &attr11 DECODE(PREDICATE_EVALUATION,NULL,'','PRED('||REPLACE(PREDICATE_EVALUATION,'STORAGE','CELL')||'),')||
                         &attr11 COMPRESS_FOR||','||
                         &attr12 DECODE(CHUNK_TABLESPACE,'Y','CHUNK,')||
                         &attr12 DECODE(SHARED,'SHARED','',SHARED||',')||
                         &attr12 NVL2(INDEX_COMPRESS_FOR,'INDEX-'||INDEX_COMPRESS_FOR||',','')||
                         &attr12 NVL2(DEF_INMEMORY_COMPRESSION,'DBIM-'||DEF_INMEMORY_COMPRESSION||'-PRIOR('||DEF_INMEMORY_PRIORITY||')-DISTRIB('||DEF_INMEMORY_DUPLICATE||')','')||
                         '',',+',',')) AS ATTRS
              FROM &CON.tablespaces) T
        USING(&tscid)
        GROUP BY &cid2,IS_TEMP,ROLLUP(TABLESPACE_NAME,FILE_ID)
        HAVING (:V1 IS NOT NULL AND grouping_id(TABLESPACE_NAME)<1) OR (:V1 IS NULL AND FILE_ID IS NULL)) a
ORDER  BY 1,IS_TEMP,USED_SPACE DESC,TABLESPACE_NAME DESC NULLS LAST;
