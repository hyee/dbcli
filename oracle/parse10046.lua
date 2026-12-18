local env=env
local parser=env.class()
local table,math,pairs,next,type,print,ipairs=table,math,pairs,next,type,print,ipairs
local tonumber,tostring,string=tonumber,tostring,string
local java=java

function parser:ctor()
    self.name='10046'
end

local PAT={}

local SORT={
    prscnt=function(s) return s.parse.cnt end,
    prscpu=function(s) return s.parse.cpu end,
    prsela=function(s) return s.parse.ela end,
    prsdsk=function(s) return s.parse.disk end,
    prsqry=function(s) return s.parse.query end,
    prscu =function(s) return s.parse.current end,
    prsmis=function(s) return s.parse.mis end,
    execnt=function(s) return s.exec.cnt end,
    execpu=function(s) return s.exec.cpu end,
    exeela=function(s) return s.exec.ela end,
    exedsk=function(s) return s.exec.disk end,
    exeqry=function(s) return s.exec.query end,
    execu =function(s) return s.exec.current end,
    exerow=function(s) return s.exec.rows end,
    exemis=function(s) return s.exec.mis end,
    fchcnt=function(s) return s.fetch.cnt end,
    fchcpu=function(s) return s.fetch.cpu end,
    fchela=function(s) return s.fetch.ela end,
    fchdsk=function(s) return s.fetch.disk end,
    fchqry=function(s) return s.fetch.query end,
    fchcu =function(s) return s.fetch.current end,
    fchrow=function(s) return s.fetch.rows end,
}

local SORT_NAMES={
    'prsela','prscpu','prscnt','prsdsk','prsqry','prscu','prsmis',
    'exeela','execpu','execnt','exedsk','exeqry','execu','exerow','exemis',
    'fchela','fchcpu','fchcnt','fchdsk','fchqry','fchcu','fchrow'
}

local function compile_patterns()
    if PAT.parsing then return end
    local Pattern=java.require('java.util.regex.Pattern')
    PAT.parsing=Pattern:compile([[^PARSING IN CURSOR #(\d+) len=(\d+) dep=(\d+) uid=(\d+) oct=(\d+) lid=(\d+) tim=(\d+) hv=(\d+) ad='([^']*)' sqlid='([^']+)']])
    PAT.call=Pattern:compile([[^(PARSE|EXEC|FETCH) #(\d+):c=(-?\d+),e=(-?\d+),p=(-?\d+),cr=(-?\d+),cu=(-?\d+),mis=(-?\d+),r=(-?\d+),dep=(\d+)(?:,og=(\d+))?(?:,plh=(\d+))?,tim=(\d+)]])
    PAT.close=Pattern:compile([[^CLOSE #(\d+):c=(-?\d+),e=(-?\d+),dep=(\d+),type=(\d+),tim=(\d+)]])
    PAT.wait=Pattern:compile([[^WAIT #(\d+): nam='([^']*)' ela=\s*(\d+)]])
    PAT.stat=Pattern:compile([[^STAT #(\d+) id=(\d+) cnt=(\d+) pid=(\d+) pos=(\d+) obj=(-?\d+) op='(.*)'\s*$]])
    PAT.xctend=Pattern:compile([[^XCTEND rlbk=(\d+), rd_only=(\d+)]])
    PAT.parse_error=Pattern:compile([[^PARSE ERROR #(\d+):len=(\d+) dep=(\d+) uid=(\d+) oct=(\d+) lid=(\d+) tim=(\d+) err=(\d+)]])
    PAT.error=Pattern:compile([[^ERROR #(\d+):err=(\d+) tim=(\d+)]])
    PAT.lob=Pattern:compile([[^LOB([A-Z]+):.*\bc=(-?\d+),e=(-?\d+)]])
    PAT.sys_temp=Pattern:compile([[(?i)"SYS_TEMP_[0-9A-F]+_[0-9A-F]+"]])
    --single pass so that literals/comments cannot leak into each other
    PAT.tok=Pattern:compile([=[(?i:n?q)'(?:\[[\s\S]*?\]'|\([\s\S]*?\)'|\{[\s\S]*?\}'|<[\s\S]*?>'|(.)[\s\S]*?\1')|(?i:n?)'(?:''|[^'])*'|/\*[\s\S]*?\*/|--[^\n]*]=])
    PAT.bind=Pattern:compile([[:(?:\d+|[A-Za-z_][\w#$]*|"[^"]+")]])
    PAT.num=Pattern:compile([[(?<![A-Za-z0-9_#$])(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?]])
    PAT.space=Pattern:compile([[\s+]])
    PAT.tim=Pattern:compile([[tim=(\d+)]])
end

local function match(name,line)
    local p=PAT[name]
    if not p then return nil end
    local m=p:matcher(line)
    if m:find() then return m end
    return nil
end

local function gstr(m,n)
    local ok,v=pcall(function() return m:group(n) end)
    if not ok or v==nil then return nil end
    v=tostring(v)
    if v=='' then return nil end
    return v
end

local function gnum(m,n)
    return tonumber(gstr(m,n) or '') or 0
end

local function repl_all(p,text,token)
    return tostring(p:matcher(text):replaceAll(token))
end

local function repl_tokens(p,text)
    local m=p:matcher(text)
    local sb=java.new('java.lang.StringBuffer')
    while m:find() do
        local c=tostring(m:group()):sub(1,1)
        m:appendReplacement(sb,(c=='/' or c=='-') and ' ' or '#V#')
    end
    m:appendTail(sb)
    return tostring(sb)
end

local function sql_key(text)
    compile_patterns()
    text=text:gsub('\r\n','\n'):gsub('\r','\n')
    text=repl_tokens(PAT.tok,text)
    text=repl_all(PAT.sys_temp,text,'"SYS_TEMP_#"')
    text=repl_all(PAT.bind,text,'#V#')
    text=repl_all(PAT.num,text,'#V#')
    text=repl_all(PAT.space,text,' ')
    return text:gsub('^ ',''):gsub(' $','')
end

local function is_10046_head(chunk)
    if chunk:find('PARSING IN CURSOR #',1,true) then return true end
    if chunk:find('\nPARSE #',1,true) or chunk:find('PARSE #',1,true)==1 then return true end
    if chunk:find('\nEXEC #',1,true) or chunk:find('EXEC #',1,true)==1 then return true end
    if chunk:find('\nFETCH #',1,true) or chunk:find('FETCH #',1,true)==1 then return true end
    if chunk:find('WAIT #',1,true) and chunk:find('nam=',1,true) then return true end
    if chunk:find('PARSE ERROR #',1,true) then return true end
    return false
end

local function starts(line,pfx)
    return line:find(pfx,1,true)==1
end

local function synth_sql_id(key)
    local h=5381
    for i=1,#key do
        h=((h*33)+key:byte(i))%1000000000000
    end
    return string.format('e%012d',h)
end

local function add_err(dst,code)
    dst.cnt=dst.cnt+1
    code=tonumber(code) or 0
    dst.errs[code]=(dst.errs[code] or 0)+1
end

local function fmt_errs(map)
    local t={}
    for code,n in pairs(map) do t[#t+1]={code,n} end
    table.sort(t,function(a,b) return a[1]<b[1] end)
    local parts={}
    for i=1,#t do parts[i]=string.format('%d x %d',t[i][1],t[i][2]) end
    return table.concat(parts,', ')
end

local function is_err_term(line)
    if line=='END OF STMT' then return true end
    if starts(line,'====') then return true end
    if starts(line,'PARSING IN CURSOR #') then return true end
    if starts(line,'PARSE #') or starts(line,'EXEC #') or starts(line,'FETCH #')
        or starts(line,'CLOSE #') or starts(line,'WAIT #') or starts(line,'BINDS #')
        or starts(line,'STAT #') or starts(line,'XCTEND') or starts(line,'PARSE ERROR')
        or starts(line,'ERROR #') or starts(line,'Trace file ')
        or starts(line,'*** ') or starts(line,'UNBOUND') or starts(line,'DEADLOCK') then
        return true
    end
    if starts(line,'LOB') and line:find(':',1,true) then return true end
    return false
end

local function zero_call()
    return {cnt=0,cpu=0,ela=0,disk=0,query=0,current=0,rows=0,mis=0}
end

local function add_call(dst,cpu,ela,disk,query,current,rows,mis)
    dst.cnt=dst.cnt+1
    dst.cpu=dst.cpu+(cpu or 0)
    dst.ela=dst.ela+(ela or 0)
    dst.disk=dst.disk+(disk or 0)
    dst.query=dst.query+(query or 0)
    dst.current=dst.current+(current or 0)
    dst.rows=dst.rows+(rows or 0)
    dst.mis=dst.mis+(mis or 0)
end

local function add_wait(map,name,ela)
    local w=map[name]
    if not w then
        w={cnt=0,ela=0,max=0}
        map[name]=w
    end
    w.cnt=w.cnt+1
    w.ela=w.ela+ela
    if ela>w.max then w.max=ela end
end

local function new_sql(key,text)
    return {
        key=key,
        text=text,
        sql_ids={},
        uid=0,oct=0,
        parse=zero_call(),
        exec=zero_call(),
        fetch=zero_call(),
        close={cnt=0,cpu=0,ela=0},
        waits={},
        nondb={cnt=0,ela=0},
        dep0_ela=0,rec_ela=0,
        files={},
        stat_lines={},
        parse_err={cnt=0,errs={}},
        exec_err={cnt=0,errs={}},
    }
end

local function new_sess()
    return {
        files_ok=0,files_skip=0,lines=0,parse_miss=0,
        sqls={},sql_id_index={},
        events={},
        nondb={cnt=0,ela=0},
        leading={cnt=0,ela=0},
        unmapped_calls=0,other_ops=0,
        parse_err=0,
        lob={cnt=0,cpu=0,ela=0},
        xctend_commit=0,xctend_rollback=0,
        paths={},
    }
end

local function total_ela(s)
    return s.parse.ela+s.exec.ela+s.fetch.ela
end

local function total_cpu(s)
    return s.parse.cpu+s.exec.cpu+s.fetch.cpu
end

local function avg(ela,cnt)
    return ela/math.max(cnt,1)
end

local usmhd_fmt
local function fmt_us(v)
    if not usmhd_fmt then
        usmhd_fmt=env.var.format_function('usmhd2')
    end
    local s=usmhd_fmt(tonumber(v) or 0)
    return (tostring(s or '0'):gsub(' +$',''))
end

local function primary_sql_id(rec)
    local best,bestn
    for id,n in pairs(rec.sql_ids) do
        if not best or n>bestn or (n==bestn and id<best) then
            best,bestn=id,n
        end
    end
    return best or ''
end

local function index_sql(sess,rec,sql_id)
    if not sql_id or sql_id=='' then return end
    rec.sql_ids[sql_id]=(rec.sql_ids[sql_id] or 0)+1
    sess.sql_id_index[sql_id]=rec.key
end

local function note_tim(st,tim)
    if not tim then return end
    if not st.first_tim then st.first_tim=tim end
    if not st.last_tim or tim>st.last_tim then st.last_tim=tim end
end

local function line_tim(line)
    local m=match('tim',line)
    if not m then return nil end
    return gnum(m,1)
end

local function credit_gap(sess,rec,gap)
    if not rec or not gap or gap<=0 then return end
    rec.nondb.ela=rec.nondb.ela+gap
    rec.nondb.cnt=rec.nondb.cnt+1
    sess.nondb.ela=sess.nondb.ela+gap
    sess.nondb.cnt=sess.nondb.cnt+1
end

local function note_dep0_call(sess,st,rec,kind,tim,cursor_id)
    note_tim(st,tim)
    if not rec then return end
    local is_start=false
    if kind=='PARSE' then
        is_start=true
        st.had_parse[cursor_id]=true
    elseif kind=='EXEC' then
        if not st.had_parse[cursor_id] then
            is_start=true
        end
        st.had_parse[cursor_id]=nil
    elseif kind=='FETCH' or kind=='CLOSE' then
        st.had_parse[cursor_id]=nil
    end
    if is_start then
        if not st.first_dep0_started then
            st.first_dep0_started=true
            local gap=tim-(st.first_tim or tim)
            if gap>0 then
                sess.leading.ela=sess.leading.ela+gap
                sess.leading.cnt=sess.leading.cnt+1
                sess.nondb.ela=sess.nondb.ela+gap
                sess.nondb.cnt=sess.nondb.cnt+1
            end
        elseif st.last_dep0_rec and st.last_dep0_end_tim then
            credit_gap(sess,st.last_dep0_rec,tim-st.last_dep0_end_tim)
        end
    end
    st.last_dep0_rec=rec
    st.last_dep0_end_tim=tim
end

local function get_or_create_sql(sess,key,text,path)
    local rec=sess.sqls[key]
    if not rec then
        rec=new_sql(key,text)
        sess.sqls[key]=rec
    end
    if path then rec.files[path]=true end
    return rec
end

local function finish_capture(sess,st,path)
    local text=table.concat(st.cap_buf,'\n')
    local key=sql_key(text)
    local rec=get_or_create_sql(sess,key,text,path)
    local meta=st.cap_meta
    if meta then
        rec.uid=meta.uid or rec.uid
        rec.oct=meta.oct or rec.oct
        index_sql(sess,rec,meta.sql_id)
        if meta.id then st.cursors[meta.id]=rec end
        if meta.tim then note_tim(st,meta.tim) end
    end
    st.capturing=false
    st.cap_meta=nil
    st.cap_buf={}
    return rec
end

local function finish_err_capture(sess,st,path)
    local text=table.concat(st.cap_buf,'\n')
    local meta=st.cap_meta_err
    st.capturing_err=false
    st.cap_meta_err=nil
    st.cap_buf={}
    sess.parse_err=sess.parse_err+1
    if text=='' then
        sess.other_ops=sess.other_ops+1
        return
    end
    local key=sql_key(text)
    local rec=get_or_create_sql(sess,key,text,path)
    if meta then
        rec.uid=meta.uid or rec.uid
        rec.oct=meta.oct or rec.oct
        if meta.id then st.cursors[meta.id]=rec end
        if meta.tim then note_tim(st,meta.tim) end
        if (meta.dep or 0)==0 and meta.tim then
            if st.last_dep0_rec==rec then
                st.last_dep0_end_tim=meta.tim
            else
                note_dep0_call(sess,st,rec,'PARSE',meta.tim,meta.id or '')
            end
        end
        add_err(rec.parse_err,meta.err)
    end
    if not next(rec.sql_ids) then
        index_sql(sess,rec,synth_sql_id(key))
    end
    return rec
end

function parser:_handle_line(sess,st,line,path)
    if st.capturing_err then
        if is_err_term(line) then
            finish_err_capture(sess,st,path)
            if starts(line,'====') then return end
        else
            st.cap_buf[#st.cap_buf+1]=line
            return
        end
    end
    if st.capturing then
        if line=='END OF STMT' then
            finish_capture(sess,st,path)
            return
        end
        if starts(line,'PARSING IN CURSOR #') or starts(line,'PARSE #') or starts(line,'EXEC #')
            or starts(line,'FETCH #') or starts(line,'CLOSE #') or starts(line,'WAIT #')
            or starts(line,'PARSE ERROR') or starts(line,'ERROR #') then
            sess.parse_miss=sess.parse_miss+1
            finish_capture(sess,st,path)
        else
            st.cap_buf[#st.cap_buf+1]=line
            return
        end
    end
    if st.skip_binds then
        if starts(line,'BINDS #') or starts(line,' Bind#') or starts(line,'  ') or line=='' then
            if starts(line,'BINDS #') then return end
            return
        end
        st.skip_binds=false
    end
    if starts(line,'PARSING IN CURSOR #') then
        local m=match('parsing',line)
        if not m then
            sess.parse_miss=sess.parse_miss+1
            return
        end
        st.capturing=true
        st.cap_buf={}
        st.cap_meta={
            id=gstr(m,1),
            len=gnum(m,2),
            dep=gnum(m,3),
            uid=gnum(m,4),
            oct=gnum(m,5),
            tim=gnum(m,7),
            hv=gstr(m,8),
            sql_id=gstr(m,10),
        }
        note_tim(st,st.cap_meta.tim)
        return
    end
    if starts(line,'PARSE ERROR') then
        local m=match('parse_error',line)
        if not m then
            sess.parse_miss=sess.parse_miss+1
            return
        end
        st.capturing_err=true
        st.cap_buf={}
        st.cap_meta_err={
            id=gstr(m,1),
            dep=gnum(m,3),
            uid=gnum(m,4),
            oct=gnum(m,5),
            tim=gnum(m,7),
            err=gnum(m,8),
        }
        note_tim(st,st.cap_meta_err.tim)
        return
    end
    if starts(line,'ERROR #') then
        local m=match('error',line)
        if not m then
            sess.parse_miss=sess.parse_miss+1
            return
        end
        local rec=st.cursors[gstr(m,1)]
        if rec then
            add_err(rec.exec_err,gnum(m,2))
        else
            sess.other_ops=sess.other_ops+1
        end
        note_tim(st,gnum(m,3))
        return
    end
    if starts(line,'BINDS #') then
        st.skip_binds=true
        return
    end
    if starts(line,'PARSE #') or starts(line,'EXEC #') or starts(line,'FETCH #') then
        local m=match('call',line)
        if not m then
            sess.parse_miss=sess.parse_miss+1
            return
        end
        local kind=gstr(m,1)
        local id=gstr(m,2)
        local cpu,ela=gnum(m,3),gnum(m,4)
        local disk,query,current=gnum(m,5),gnum(m,6),gnum(m,7)
        local mis,rows,dep=gnum(m,8),gnum(m,9),gnum(m,10)
        local tim=line_tim(line) or gnum(m,13)
        note_tim(st,tim)
        local rec=st.cursors[id]
        if not rec then
            sess.unmapped_calls=sess.unmapped_calls+1
            return
        end
        local dst=rec.parse
        if kind=='EXEC' then dst=rec.exec
        elseif kind=='FETCH' then dst=rec.fetch end
        add_call(dst,cpu,ela,disk,query,current,rows,mis)
        if dep==0 then
            rec.dep0_ela=rec.dep0_ela+ela
            note_dep0_call(sess,st,rec,kind,tim,id)
        else
            rec.rec_ela=rec.rec_ela+ela
        end
        return
    end
    if starts(line,'CLOSE #') then
        local m=match('close',line)
        if not m then
            sess.parse_miss=sess.parse_miss+1
            return
        end
        local id=gstr(m,1)
        local cpu,ela,dep,tim=gnum(m,2),gnum(m,3),gnum(m,4),gnum(m,6)
        note_tim(st,tim)
        local rec=st.cursors[id]
        if not rec then
            sess.unmapped_calls=sess.unmapped_calls+1
            return
        end
        rec.close.cnt=rec.close.cnt+1
        rec.close.cpu=rec.close.cpu+cpu
        rec.close.ela=rec.close.ela+ela
        if dep==0 then
            note_dep0_call(sess,st,rec,'CLOSE',tim,id)
        end
        return
    end
    if starts(line,'WAIT #') then
        local m=match('wait',line)
        if not m then
            sess.parse_miss=sess.parse_miss+1
            return
        end
        local id=gstr(m,1)
        local name=gstr(m,2) or ''
        local ela=gnum(m,3)
        st.file_waits=st.file_waits+1
        note_tim(st,line_tim(line))
        add_wait(sess.events,name,ela)
        if id~='0' then
            local rec=st.cursors[id]
            if rec then add_wait(rec.waits,name,ela) end
        end
        return
    end
    if starts(line,'STAT #') then
        local m=match('stat',line)
        if not m then
            sess.parse_miss=sess.parse_miss+1
            return
        end
        local id=gstr(m,1)
        local rec=st.cursors[id]
        if not rec then return end
        if gnum(m,2)==1 then rec.stat_lines={} end
        rec.stat_lines[#rec.stat_lines+1]=line
        return
    end
    if starts(line,'XCTEND') then
        local m=match('xctend',line)
        if m then
            if gnum(m,1)==1 then
                sess.xctend_rollback=sess.xctend_rollback+1
            else
                sess.xctend_commit=sess.xctend_commit+1
            end
        end
        note_tim(st,line_tim(line))
        return
    end
    if starts(line,'LOB') then
        local m=match('lob',line)
        if m then
            sess.lob.cnt=sess.lob.cnt+1
            sess.lob.cpu=sess.lob.cpu+gnum(m,2)
            sess.lob.ela=sess.lob.ela+gnum(m,3)
        else
            sess.other_ops=sess.other_ops+1
        end
        note_tim(st,line_tim(line))
        return
    end
end

function parser:_ingest_file(sess,path)
    local f=os.open(path)
    env.checkerr(f,'Unable to open file: %s',path)
    local function work()
        local head=f:read(65536) or ''
        if not is_10046_head(head) then
            sess.files_skip=sess.files_skip+1
            return false
        end
        f:seek('set',0)
        local st={
            cursors={},
            capturing=false,
            capturing_err=false,
            cap_meta=nil,
            cap_meta_err=nil,
            cap_buf={},
            skip_binds=false,
            first_tim=nil,
            last_tim=nil,
            last_dep0_rec=nil,
            last_dep0_end_tim=nil,
            first_dep0_started=false,
            had_parse={},
            file_waits=0,
        }
        local lines0=sess.lines
        sess.paths[#sess.paths+1]=path
        sess.files_ok=sess.files_ok+1
        for line in f:lines() do
            if line:sub(-1)=='\r' then line=line:sub(1,-2) end
            sess.lines=sess.lines+1
            self:_handle_line(sess,st,line,path)
        end
        if st.capturing then
            sess.parse_miss=sess.parse_miss+1
            finish_capture(sess,st,path)
        end
        if st.capturing_err then
            finish_err_capture(sess,st,path)
        end
        if st.last_dep0_rec and st.last_tim and st.last_dep0_end_tim then
            credit_gap(sess,st.last_dep0_rec,st.last_tim-st.last_dep0_end_tim)
        end
        local nsql=0
        for _,rec in pairs(sess.sqls) do
            if rec.files[path] then nsql=nsql+1 end
        end
        return true,sess.lines-lines0,nsql,st.file_waits
    end
    local ok,a,b,c,d=pcall(work)
    f:close()
    if not ok then error(a) end
    return a,b,c,d
end

function parser:close()
    self.sess=nil
end

function parser:open(path)
    env.checkhelp(path)
    compile_patterns()
    local typ,fullname=os.exists(path)
    env.checkerr(typ,'Path not found: %s',path)
    local sess=new_sess()
    local clock=os.timer()
    local function report_file(ok,fullname,nlines,nsql,nwaits,elapsed)
        print(string.format('%s  %s  lines=%d sqls=%d waits=%d  %.3fs',
            ok and 'ok' or 'skip',fullname,nlines or 0,nsql or 0,nwaits or 0,elapsed))
    end
    if typ=='directory' or typ=='dir' then
        local files=os.list_dir(fullname,'trc',1)
        table.sort(files,function(a,b) return a.fullname<b.fullname end)
        for i=1,#files do
            local rec=files[i]
            if rec.type=='file' then
                local t0=os.timer()
                local ok,nlines,nsql,nwaits=self:_ingest_file(sess,rec.fullname)
                report_file(ok,rec.fullname,nlines,nsql,nwaits,os.timer()-t0)
            end
        end
    else
        local t0=os.timer()
        local ok,nlines,nsql,nwaits=self:_ingest_file(sess,fullname)
        report_file(ok,fullname,nlines,nsql,nwaits,os.timer()-t0)
    end
    self.sess=sess
    local nsql=0
    for _ in pairs(sess.sqls) do nsql=nsql+1 end
    print('')
    print(string.format('%d files, %d skipped, %d sql, %d lines, %d parse-miss, %.3fs',
        sess.files_ok,sess.files_skip,nsql,sess.lines,sess.parse_miss,os.timer()-clock))
    if sess.parse_miss>0 then
        env.warn('%d lines failed to match; results may be incomplete.',sess.parse_miss)
    end
end

local function sql_preview(text)
    return (text or ''):gsub('%s+',' '):sub(1,80)
end

local function count_files(rec)
    local n=0
    for _ in pairs(rec.files) do n=n+1 end
    return n
end

local function fmt_begin()
    env.var.define_column('Parse|Ela,Parse|Avg,Exec|Ela,Exec|Avg,Fetch|Ela,Fetch|Avg,Total|Ela,Total|Cpu,NonDB|Ela,NonDB|Avg,ELA,AVG,MAX,elapsed,cpu','for','usmhd2')
    env.var.define_column('ELA%','for','pct3')
end

local function fmt_end()
    env.var.define_column('Parse|Ela,Parse|Avg,Exec|Ela,Exec|Avg,Fetch|Ela,Fetch|Avg,Total|Ela,Total|Cpu,NonDB|Ela,NonDB|Avg,ELA,AVG,MAX,elapsed,cpu,ELA%','clear')
end

local function fmt_stat_op(op)
    return (op:gsub('time=(%d+)%s*us', function(n)
        return 'time='..fmt_us(tonumber(n))
    end))
end

local function stat_plan_rows(rec)
    local nodes,byid={},{}
    for _,line in ipairs(rec.stat_lines) do
        local m=match('stat',line)
        if m then
            local id=gnum(m,2)
            local n={id=id,cnt=gnum(m,3),pid=gnum(m,4),op=gstr(m,7) or ''}
            nodes[#nodes+1]=n
            byid[id]=n
        end
    end
    table.sort(nodes,function(a,b) return a.id<b.id end)
    local depth={}
    local function dep(n)
        local d=depth[n.id]
        if d then return d end
        depth[n.id]=0
        local p=n.pid
        if p and p~=0 and byid[p] then
            depth[n.id]=dep(byid[p])+1
        end
        return depth[n.id]
    end
    local rows={}
    for _,n in ipairs(nodes) do
        rows[#rows+1]={n.cnt,string.rep(' ',dep(n))..fmt_stat_op(n.op)}
    end
    return rows
end

function parser:summary(sort)
    local sess=self.sess
    local keyfn
    if sort and sort~='' then
        keyfn=SORT[sort:lower()]
        env.checkerr(keyfn,'Unknown sort "%s". Valid: %s',sort,table.concat(SORT_NAMES,', '))
    else
        keyfn=total_ela
    end
    local list={}
    for _,rec in pairs(sess.sqls) do list[#list+1]=rec end
    table.sort(list,function(a,b)
        local ka,kb=keyfn(a),keyfn(b)
        if ka==kb then return primary_sql_id(a)<primary_sql_id(b) end
        return ka>kb
    end)
    local rows={{'SQL_ID','|','Parse|Count','Parse|Ela','Parse|Avg','|',
                 'Exec|Count','Exec|Ela','Exec|Avg','|',
                 'Fetch|Count','Fetch|Ela','Fetch|Avg','|',
                 'Total|Ela','Total|Cpu','|',
                 'NonDB|Ela','NonDB|Avg','|',
                 'Total|Disk','Total|Query','Total|Rows','|',
                 'Err|Count','|','SQL'}}
    local tot={
        pc=0,pe=0,ec=0,ee=0,fc=0,fe=0,
        cpu=0,ela=0,nondb=0,nc=0,disk=0,query=0,rows=0,err=0,
        pcpu=0,ecpu=0,fcpu=0,pdisk=0,edisk=0,fdisk=0,
        pq=0,eq=0,fq=0,pr=0,er=0,fr=0,
    }
    for i=1,#list do
        local s=list[i]
        local ela=total_ela(s)
        local cpu=total_cpu(s)
        tot.pc=tot.pc+s.parse.cnt; tot.pe=tot.pe+s.parse.ela; tot.pcpu=tot.pcpu+s.parse.cpu
        tot.ec=tot.ec+s.exec.cnt; tot.ee=tot.ee+s.exec.ela; tot.ecpu=tot.ecpu+s.exec.cpu
        tot.fc=tot.fc+s.fetch.cnt; tot.fe=tot.fe+s.fetch.ela; tot.fcpu=tot.fcpu+s.fetch.cpu
        tot.ela=tot.ela+ela; tot.cpu=tot.cpu+cpu
        tot.nondb=tot.nondb+s.nondb.ela; tot.nc=tot.nc+s.nondb.cnt
        tot.disk=tot.disk+s.parse.disk+s.exec.disk+s.fetch.disk
        tot.query=tot.query+s.parse.query+s.exec.query+s.fetch.query
        tot.rows=tot.rows+s.parse.rows+s.exec.rows+s.fetch.rows
        tot.err=tot.err+s.parse_err.cnt
        rows[#rows+1]={
            primary_sql_id(s),'|',
            s.parse.cnt,s.parse.ela,avg(s.parse.ela,s.parse.cnt),'|',
            s.exec.cnt,s.exec.ela,avg(s.exec.ela,s.exec.cnt),'|',
            s.fetch.cnt,s.fetch.ela,avg(s.fetch.ela,s.fetch.cnt),'|',
            ela,cpu,'|',
            s.nondb.ela,avg(s.nondb.ela,s.nondb.cnt),'|',
            s.parse.disk+s.exec.disk+s.fetch.disk,
            s.parse.query+s.exec.query+s.fetch.query,
            s.parse.rows+s.exec.rows+s.fetch.rows,'|',
            s.parse_err.cnt,'|',
            sql_preview(s.text)
        }
    end
    rows[#rows+1]={
        'TOTAL','|',
        tot.pc,tot.pe,avg(tot.pe,tot.pc),'|',
        tot.ec,tot.ee,avg(tot.ee,tot.ec),'|',
        tot.fc,tot.fe,avg(tot.fe,tot.fc),'|',
        tot.ela,tot.cpu,'|',
        tot.nondb,avg(tot.nondb,tot.nc),'|',
        tot.disk,tot.query,tot.rows,'|',
        tot.err,'|',''
    }
    if sess.leading.ela>0 then
        rows[#rows+1]={
            'LEADING','|',
            0,0,0,'|',
            0,0,0,'|',
            0,0,0,'|',
            0,0,'|',
            sess.leading.ela,avg(sess.leading.ela,sess.leading.cnt),'|',
            0,0,0,'|',
            0,'|','(file-head gap, not attributed to a SQL)'
        }
    end
    fmt_begin()
    env.grid.print(rows)
    local evs={}
    local wait_ela=0
    for name,w in pairs(sess.events) do
        evs[#evs+1]={name=name,cnt=w.cnt,ela=w.ela}
        wait_ela=wait_ela+w.ela
    end
    table.sort(evs,function(a,b) return a.ela>b.ela end)
    local erows={{'EVENT','COUNT','ELA','AVG','ELA%'}}
    local n=math.min(10,#evs)
    for i=1,n do
        local e=evs[i]
        erows[#erows+1]={e.name,e.cnt,e.ela,avg(e.ela,e.cnt),wait_ela==0 and 0 or e.ela/wait_ela}
    end
    if #evs>0 then
        print('')
        print('Top wait events (breakdown; not added to ELA or NONDB):')
        env.grid.print(erows)
    end
    if sess.parse_err>0 then
        print('')
        print(string.format('PARSE ERROR: %d occurrences (counted per error line; not added to PARSE#).',sess.parse_err))
    end
    if sess.lob.cnt>0 then
        print('')
        print(string.format('LOB ops: %d, cpu=%s, ela=%s (session-level; not added to ELA).',
            sess.lob.cnt,fmt_us(sess.lob.cpu),fmt_us(sess.lob.ela)))
    end
    fmt_end()
end

function parser:sql(sql_id)
    env.checkhelp(sql_id)
    local sess=self.sess
    local key=sess.sql_id_index[sql_id]
    if not key and #sql_id>=8 then
        local hits={}
        local seen={}
        for id,k in pairs(sess.sql_id_index) do
            if id:find(sql_id,1,true)==1 and not seen[k] then
                hits[#hits+1]={id,k}
                seen[k]=true
            end
        end
        env.checkerr(#hits~=0,'SQL %s not found. Run 10046 summary.',sql_id)
        if #hits>1 then
            local ids={}
            for i=1,#hits do ids[i]=hits[i][1] end
            table.sort(ids)
            env.checkerr(false,'Ambiguous sql_id prefix, %d matches: %s',#hits,table.concat(ids,', '))
        end
        key=hits[1][2]
        sql_id=hits[1][1]
    end
    env.checkerr(key,'SQL %s not found. Run 10046 summary.',sql_id)
    local rec=sess.sqls[key]
    env.checkerr(rec,'SQL %s not found. Run 10046 summary.',sql_id)
    local aliases={}
    local main=primary_sql_id(rec)
    for id,_ in pairs(rec.sql_ids) do
        if id~=main then aliases[#aliases+1]=id end
    end
    table.sort(aliases)
    print(string.format('SQL_ID: %s',main))
    if #aliases>0 then print('Aliases: '..table.concat(aliases,', ')) end
    print(string.format('uid=%s oct=%s files=%d',tostring(rec.uid),tostring(rec.oct),count_files(rec)))
    print(rec.text)
    print('')
    local calls={
        {'call','count','cpu','elapsed','disk','query','current','rows'},
        {'Parse',rec.parse.cnt,rec.parse.cpu,rec.parse.ela,rec.parse.disk,rec.parse.query,rec.parse.current,rec.parse.rows},
        {'Execute',rec.exec.cnt,rec.exec.cpu,rec.exec.ela,rec.exec.disk,rec.exec.query,rec.exec.current,rec.exec.rows},
        {'Fetch',rec.fetch.cnt,rec.fetch.cpu,rec.fetch.ela,rec.fetch.disk,rec.fetch.query,rec.fetch.current,rec.fetch.rows},
        {'total',
            rec.parse.cnt+rec.exec.cnt+rec.fetch.cnt,
            total_cpu(rec),total_ela(rec),
            rec.parse.disk+rec.exec.disk+rec.fetch.disk,
            rec.parse.query+rec.exec.query+rec.fetch.query,
            rec.parse.current+rec.exec.current+rec.fetch.current,
            rec.parse.rows+rec.exec.rows+rec.fetch.rows},
    }
    fmt_begin()
    env.grid.print(calls)
    print('')
    print('Misses in library cache during parse: '..tostring(rec.parse.mis))
    if rec.parse_err.cnt>0 then
        print(string.format('Parse errors: %d (%s)',rec.parse_err.cnt,fmt_errs(rec.parse_err.errs)))
    end
    if rec.exec_err.cnt>0 then
        print(string.format('Execute errors: %d (%s)',rec.exec_err.cnt,fmt_errs(rec.exec_err.errs)))
    end
    print('Depth-0 elapsed: '..fmt_us(rec.dep0_ela))
    print('Recursive elapsed: '..fmt_us(rec.rec_ela))
    print(string.format('Non-DB: %d gaps, ela=%s, avg=%s',
        rec.nondb.cnt,fmt_us(rec.nondb.ela),fmt_us(avg(rec.nondb.ela,rec.nondb.cnt))))
    local evs={}
    for name,w in pairs(rec.waits) do
        evs[#evs+1]={name=name,cnt=w.cnt,ela=w.ela,max=w.max or 0}
    end
    table.sort(evs,function(a,b) return a.ela>b.ela end)
    if #evs>0 then
        print('')
        print('Wait events for this SQL:')
        local erows={{'EVENT','COUNT','MAX','ELA','AVG'}}
        local n=math.min(30,#evs)
        for i=1,n do
            local e=evs[i]
            erows[#erows+1]={e.name,e.cnt,e.max,e.ela,avg(e.ela,e.cnt)}
        end
        env.grid.print(erows)
        if #evs>30 then print(string.format('%d more wait events not shown.',#evs-30) ) end
        print('Wait events are a breakdown of call elapsed; they are not added to NONDB.')
    end
    fmt_end()
    if #rec.stat_lines>0 then
        local prows=stat_plan_rows(rec)
        print('')
        if #prows>0 then
            local rows={{'Rows','Row Source Operation'}}
            for i=1,#prows do rows[#rows+1]=prows[i] end
            env.grid.print(rows)
        else
            print('Row Source Operations')
            for i=1,#rec.stat_lines do
                print(rec.stat_lines[i])
            end
        end
    end
end

function parser:run_command(cmd,...)
    env.checkhelp(cmd)
    cmd=tostring(cmd):lower()
    local func=self.cmds[cmd]
    env.checkerr(func,'No such command: %s',cmd)
    env.checkerr(cmd=='open' or cmd=='close' or self.sess,'Please open a 10046 trace file or directory first.')
    func(self,...)
end

function parser:__onload()
    compile_patterns()
    self.cmds={
        open=self.open,
        close=self.close,
        summary=self.summary,
        sql=self.sql,
    }
    local help=[[Analyze 10046 SQL trace. Type 'help @@NAME' for more detail.
Usage: @@NAME {open <file|dir>|close|summary [<sort>]|sql <sql_id>}
[| grid:{topic='List of 10046 Commands'}
         | Command | Description |
         | open <file path>\|<directory> | Load one trace or every .trc in the directory |
         | close | Drop the loaded session |
         | summary [<sort>] | List SQLs and top 10 events. Sort words mimic tkprof (prsela, exeela, fchela, ...) |
         | sql <sql_id> | tkprof-style report for one SQL |]
]]
    env.set_command(self,self.name,help,self.run_command,false,5)
end

function parser:__onunload()
    self:close()
end

parser._sql_key=sql_key
parser._is_10046_head=is_10046_head
parser._match=match
parser._compile_patterns=compile_patterns
parser._new_sess=new_sess

return parser.new()
