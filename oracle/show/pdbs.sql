/*[[Show gv$pdbs
    --[[
        @check_version: 12.1={}
    --]]
]]*/

--set pivot 30 PIVOTSORT NAME
set colsize 32
col total_size for kmg
SELECT * FROM gv$pdbs ORDER BY con_id, inst_id;
