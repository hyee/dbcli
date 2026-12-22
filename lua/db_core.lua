local java,env,table,math,loader,pcall,os=java,env,table,math,loader,pcall,os
local cfg,grid,bit,string,type,pairs,ipairs=env.set,env.grid,env.bit,env.string,type,pairs,ipairs
local read=reader
local event=env.event and env.event.callback or nil
local db_core=env.class()
local db_Types,__stmts,__source={},{},{}
local system=java.system
db_core.NOT_ASSIGNED='__NO_ASSIGNMENT__'

local proxy_type=nil
local set_proxy=function(addr,port)
    if not proxy_type then return end
    if addr then
        if proxy_type=='http' then
            system:setProperty('https.proxyHost',addr)
            system:setProperty('https.proxyPort',port)
        else
            system:setProperty('socksProxyHost',addr)
            system:setProperty('socksProxyPort',port)
        end
    else
        if proxy_type=='http' then
            system:clearProperty('https.proxyHost')
            system:clearProperty('https.proxyPort')
        else
            system:clearProperty('socksProxyHost')
            system:clearProperty('socksProxyPort')
        end
        proxy_type=nil
    end
end

local function is_closed(rs)
    if type(rs)~='userdata' or type(rs.isClosed)~="function" then return true end
    return rs:isClosed()
end

local function close(rs)
    if type(rs)~='userdata' or type(rs.close)~="function" then return nil end
    rs:close()
    __stmts[rs]=nil
    __source[rs]=nil
end

function db_Types:set(typeName,value,conn)
    local typ=self[typeName]
    if not typ and typeName=='NUMBER' then typ=self['NUMERIC'] end
    if value==nil or value==db_core.NOT_ASSIGNED then
        return 'setNull',typ.id
    else
        return typ.setter,typ.handler and typ.handler(value,'set',conn) or value
    end
end

function db_Types:getTypeName(typeID)
    return self[typeID] and self[typeID].name
end

--return column value according to the specific resulset and column index
function db_Types:get(position,typeName,res,conn)
    --local value=res:getObject(position)
    --if value==nil then return nil end
    local getter=self[typeName].getter
    local rtn,value=pcall(res[getter],res,position)
    if not rtn and typeName=='CURSOR' then
        --print(tostring(value))
        return nil 
    end
    env.checkerr(rtn,value)
    if value == nil or res:wasNull() then return nil end
    if not self[typeName].handler then return value end
    return self[typeName].handler(value,'get',conn,res)
end

local number_types={
        INT      = 1,
        MEDIUMINT= 1,
        BIGINT   = 1,
        TINYINT  = 1,
        SMALLINT = 1,
        DECIMAL  = 1,
        DOUBLE   = 1,
        FLOAT    = 1,
        INTEGER  = 1,
        NUMERIC  = 1,
        NUMBER   = 1
    }

-- A JDBC decimal is text, not a binary float. Never use the absence of an
-- exponent as proof of precision: 9999999999999.9999 rounds to an integer.
local function numeric_value(value)
    if type(value) ~= 'string' then return value end
    local n = tonumber(value)
    if not n or n ~= n or math.abs(n) >= 9007199254740992 then return value end
    local rendered = tostring(n)
    if rendered == value and not rendered:find('[eE]') then return n end

    -- Compare ordinary decimals without padding, never round a second time.
    local sign, whole, fraction = value:match('^([+-]?)(%d*)%.?(%d*)$')
    if not sign then return value end
    whole = whole:gsub('^0+', '')
    fraction = fraction:gsub('0+$', '')
    if whole == '' then whole = '0' end
    if sign == '-' and n ~= 0 then whole = '-' .. whole end
    if fraction == '' then
        -- LuaJIT tostring switches to exponent notation before the last safe integer.
        if n == 0 or string.format('%.0f', n) == whole then return n end
    elseif rendered == whole .. '.' .. fraction then
        return n
    end
    return value
end

function db_Types:load_sql_types(className)
    local typ=java.require(className)
    local m2={
        [1]={getter="getBoolean",setter="setBoolean"},
        [2]={getter="getString",setter="setDouble",
            handler=function(result,action,conn)
                if action == 'get' then return numeric_value(result) end
                return result
            end},
        [3]={getter="getArray",setter='setArray',
             handler=function(result,action,conn)
                if action=="get" then
                    local str="{"
                    for k,v in java.ipairs(result:getArray()) do
                        str=str..v..",\n "
                    end
                    if #str>1 then str=str:sub(1,-4) end
                        str=str.."}"
                    return str
                else
                    return conn:createArrayOf("VARCHAR", result);
                end
            end},

        [4]={getter='getClob',setter='setStringForClob',--setString
             handler=function(result,action,conn,res)
                if action=="get" then
                    local succ,len=pcall(result.length,result)
                    if not succ then return nil end
                    local str=result:getSubString(1,len)
                    pcall(result.free,result)
                    return str
                end
                return result
            end},

        [5]={getter='getBlob',setter='setBytesForBlob', --setBytes
             handler=function(result,action,conn)
                if action=="get" then
                    local israw=cfg.get("CONVERTRAW2HEX")=='on'
                    local succ,len=pcall(result.length,result)
                    if not succ then return nil end
                    local str=result:getBytes(1,israw and len or math.min(256,len))
                    pcall(result.free,result)
                    if not israw then
                        str=string.rep('%2X',#str):format(str:byte(1,#str)):gsub(' ','0')
                    end
                    return str
                else
                    return java.cast(result,'java.lang.String'):getBytes()
                end
            end},
        [6]={getter='getObject',setter='setObject',
             handler=function(result,action,conn)
                if action=="get" then
                    return java.cast(result,'java.sql.ResultSet')
                end
            end},

        [7]={getter='getCharacterStream',setter='setBytes',
             handler=function(result,action,conn)
                if action=="get" then
                    return ""
                end
            end},
        --Oracle date
        [8]={getter='getString',setter='setString',
             handler=function(result,action,conn)
                if action=="get" then
                    result= result:gsub('%.0+$',''):gsub('%s0+:0+:0+$','')
                    return result
                end
            end},
        [9]={getter='getObject',setter='setObject',
             handler=function(result,action,conn)
                if action=="get" then
                    return loader:object2String(result)
                end
            end},
    }
    local m1={
        BOOLEAN  = m2[1],
        --ARRAY    = m2[3],
        CLOB     = m2[4],
        NCLOB    = m2[4],
        BLOB     = m2[5],
        CURSOR   = m2[6],
        DATE     = m2[8],
        TIMESTAMP= m2[8],
        OPAQUE   = m2[9],
        ARRAY    = m2[9],
        STRUCT   = m2[9]
    }
    for k,v in java.fields(typ) do
        if type(k) == "string" and k:match('^[%u_%d]+$') and k~='NULL' and k~='UNKNOWN' then
            -- A constant class such as com.mysql.cj.MysqlType yields the enum itself, while JDBC
            -- setters take the wrapped java.sql.Types code. Its ids are already aliased by the
            -- java.sql.Types pass, so only that one owns the numeric keys.
            local numeric=type(v)=="number"
            if type(v)=="userdata" then v=v:getJdbcType() end
            local m=m1[k] or (number_types[k] and m2[2]) or {getter="getString",setter="setString"}
            self[k]={id=v,name=k,getter=m.getter,setter=m.setter,handler=m.handler}
            if numeric then self[v]=self[k] end
        end
    end
end

local ResultSet=env.class()

function ResultSet:getHeads(rs)
    if self[rs] then return self[rs] end
    loader:setCurrentResultSet(rs)
    local meta=rs:getMetaData()
    local len=meta:getColumnCount()
    local colinfo={}
    local titles={}
    for i=1,len,1 do
        local cname=meta:getColumnLabel(i) or ''
        local dtype=(meta:getColumnTypeName(i) or ''):upper()
        colinfo[i]={
            column_name=cname,
            data_typeName=dtype,
            data_type=meta:getColumnType(i),
            data_size=meta:getColumnDisplaySize(i),
            data_precision=meta:getPrecision(i),
            data_scale=meta:getScale(i),
            is_number=number_types[dtype:match("^%w+")]
        }
        titles[i]=colinfo[i].column_name
        colinfo[cname:upper()]=i
    end

    colinfo.__titles,titles.colinfo,self[rs]=titles,colinfo,colinfo
    return colinfo
end

function ResultSet:get(column_id,data_type,rs,conn)
    local org_id=column_id
    if type(column_id) == "string" then
        local cols=self[rs] or self:getHeads(rs)
        column_id=cols[column_id:upper()]
        env.checkerr(column_id,"Unable to detect column '"..org_id.."' in db metadata!")
        data_type=cols[column_id].data_type
    end
    return db_Types:get(column_id,data_type,rs,conn)
end

--return one row for a result set, if packerounter EOF, then return nil
--The first rows is the title
function ResultSet:fetch(rs,conn,null_value)
    local cols=self[rs]
    if not self[rs] then return self:getHeads(rs).__titles end
   
    if not rs:next() then
        self:close(rs)
        return nil
    end

    local size=#cols
    local result=table.new(size,2)
    for i=1,size,1 do
        local value=self:get(i,cols[i].data_type,rs,conn)
        result[i]=value~=nil and value or null_value or ""
    end

    return result
end

function ResultSet:close(rs)
    if rs then
        close(rs)
        if self[rs] then self[rs]=nil end
    end
    local clock=os.timer()
    --release the resultsets if they have been closed(every 1 min)
    if  self.__clock then
        if clock-self.__clock > 60 then
            local attrs=getmetatable(self).__index
            for k,v in pairs(attrs) do
                if type(k)=='userdata' and is_closed(k) then
                    attrs[k]=nil
                    __stmts[k]=nil
                    __source[k]=nil
                end
            end
            self.__clock=clock
        end
    else
        self.__clock=clock
    end
end

local long_data_types={
    BLOB=1,LONGBLOB=1,MEDIUMBLOB=1,LONGVARBINARY=1,VARBINARY=1,LONGRAW=1,
    CLOB=1,LONGVARCHAR=1,LONGNVARCHAR=1,NCLOB=1,
    SQLXML=1,TEXT=1,MEDIUMTEXT,LONGTEXT=1,
    JSON=1,JSONB=1
}

local raw_types={
    BLOB=1,LONGBLOB=1,MEDIUMBLOB=1,TINYBLOB=1,
    RAW=1,BINARY=1,LONGVARBINARY=1,VARBINARY=1,LONGRAW=1
}

function ResultSet:rows(rs,count,null_value,is_close)
    if is_closed(rs) then return end
    count=tonumber(count) or -1
    local titles=self:getHeads(rs)
    local head=titles.__titles
    local rows={}
    local cols=#head
    if not titles[1] then return end
    local dtype=titles[1].data_typeName
    local is_lob=cols==1 and long_data_types[dtype]
    
    null_value=null_value or ''
    if count~=0 then
        rows=self.db:call_sql_method('ON_SQL_ERROR',__source[rs] or '',loader.fetchResult,loader,rs,count)
        local isnum,isblob={},{}
        for j=1,cols do
            local info=head.colinfo[j]
            isnum[j]=info.is_number
            isblob[j]=info.data_typeName=="BLOB"
        end
        for i=1,#rows do
            local row=rows[i]
            for j=1,cols do
                local v=row[j]
                if v~=nil then
                    if type(v)=="userdata" then v=tostring(v); row[j]=v end
                    if is_lob and type(v)=="string" and #v>256 then
                        local binary=raw_types[dtype]~=nil
                        print('Result written to '..env.write_cache(dtype:lower()..'_'..i..'.'..(binary and 'dat' or 'txt'),binary and v:fromhex() or v,binary))
                    end
                    if isblob[j] then
                        --kept in Lua: the untruncated text above is what the cache write needs
                        row[j]=tostring(v):sub(1,256)
                    elseif isnum[j] and type(v)~="number" then
                        row[j] = numeric_value(v)
                    end
                elseif isnum[j] then
                    row[j]=''
                else
                    row[j]=null_value
                end
            end
        end
    end
    rows.verticals=__stmts[rs]
    if (is_close==true or count <0 ) then
        self:close(rs)
    end
    table.insert(rows,1,head)
    return rows
end

function ResultSet:print(res,conn,prefix,verticals,is_close)
    local result,hdl={},nil
    if is_closed(res) then return end
    local cols=self:getHeads(res)
    if #cols==1 then
        if cfg.get("pipequery")=="on" then
            res:setFetchSize(2)
            loader:AsyncPrintResult(res,env.space,300)
            return
        end
    end
    res:setFetchSize(cfg.get("FETCHSIZE"))
    verticals=verticals or __stmts[res]
    local maxrows,pivot=verticals or cfg.get("printsize"),cfg.get("pivot")
    if pivot~=0 and not verticals then maxrows=math.abs(pivot) end
    local result=self:rows(res,maxrows,cfg.get('null'),is_close~=false)
    if not result then return end
    local has_lob=false
    for j=1,#cols do
        has_lob=long_data_types[cols[j].data_typeName]
        if has_lob then
            break
        end
    end
    --deal with OOM
    if has_lob then
        for i=2,#result do
            local row=result[i]
            for j=1,#cols do
                local v=row[j]
                if type(v)=='string' then
                    local pos=raw_types[cols[j].data_typeName] and 1024 or 4194304
                    if #v>pos then
                        row[j]=v:sub(1,pos)
                    end
                end
            end
        end
    end
    result.verticals=verticals
    if pivot==0 and not verticals then
        hdl=grid.new()
        hdl.verticals=verticals
        if #cols==1 and #result==2 and cfg.get('colwrap')==0 then
            cfg.set('colwrap',console:getScreenWidth()-#env.space*2)
        end
        for idx,row in ipairs(result) do 
            hdl:add(row)
        end
    end
    grid.print(hdl or result,nil,nil,nil,nil,prefix,(cfg.get("feed")=="on" and db_core.get_feed('SELECT',#result-1) or "").."\n")
    return result
end

db_core.db_types = db_Types
db_core.feed_list={
    UPDATE  ="%d rows updated",
    INSERT  ="%d rows inserted",
    DELETE  ="%d rows deleted",
    SELECT  ="\n%d rows returned",
    WITH    ="\n%d rows returned",
    SHOW    ="\n%d rows returned",
    MERGE   ="%d rows merged",
    ALTER   ="%s altered",
    DROP    ="%s dropped",
    CREATE  ="%s created",
    COMMIT  ="Committed",
    ROLLBACK="Rollbacked",
    GRANT   ="Granted",
    REVOKE  ="Revoked",
    TRUNCATE="Truncated",
    SET     ="Variable set",
    USE     ="Database changed",
    DESC    ='',
    DESCRIBE='',
    EXPLAIN =''
}

db_core.readonly_list={
    SELECT=true,
    WITH=true,
    FETCH=true,
    DECLARE=true,
    BEGIN=true,
    ALTER={SESSION=true},
    EXECUTE=true,
    CALL=true,
    EXEC=true,
    DO=true,
    START=true,
    HELP=true,
    USE=true,
    DESCRIBE=true,
    DESC=true,
    EXPLAIN=true,
    SHOW=true,
    SET=true
}

local excluded_keywords={
    OR=1,
    REPLACE=1,
    NONEDITIONABLE=1,
    EDITIONABLE=1,
    NO=1,
    FORCE=1,
    BODY=1,
    EDITIONING=1
}

local _command_pieces={}
function db_core.get_command_type(sql)
    local piece=sql:sub(1,128)
    if _command_pieces[piece] then return table.unpack(_command_pieces[piece]) end
    local list={}
    for word in sql:sub(1,1024):gsub("%s*/%*.-%*/%s*",' '):gmatch('%a[%w_%#%$%."`]+') do
        local w=word:upper()
        if not excluded_keywords[w] then
            list[#list+1]=(#list < 3 and w or word):gsub('["`]','')
            if #list > 3 then break end
        end
    end
    for i=#list+1,3 do list[i]='' end
    if #piece>=128 then
        _command_pieces[piece]=list
    end
    return table.unpack(list)
end

local sec2num
function db_core.get_feed(sql,result)
    if env.var then
        sec2num=env.var.format_function("smhd3")
    end

    if cfg.get("feed")~="on" or not sql then return end
    local secs=''
    if db_core.__start_clock then
        secs=' (' ..sec2num(os.timer()-db_core.__start_clock)..').'
    end
    local cmd,obj=db_core.get_command_type(sql)
    local feed=db_core.feed_list[cmd] 
    if feed then
        if feed=='' then return end
        feed=feed..secs
        if feed:find('%d',1,true) then
            if type(result)=="number" then return feed:format(result) end
            return
        else
            return feed:format(obj:initcap())
        end
    end
    if type(result)=="number" and result>0 then return result.." rows impacted"..secs end
    return 'Statement completed'..secs
end

function db_core.print_feed(sql,result)
    local rtn=db_core.get_feed(sql,result)
    if rtn then print(rtn) end 
end

function db_core:ctor()
    self.resultset = ResultSet.new()
    self.resultset.db=self
    self.db_types:load_sql_types('java.sql.Types')
    self.__stmts = __stmts
    self.test_connection_sql="SELECT 1"
    self.type="unknown"
    env.set_command(self,"commit","#commit",self.commit,false,1)
    env.set_command(self,"rollback","#rollback",self.rollback,false,1)
end


function db_core:login(account,list)
    if list.account_type and list.account_type~='database' then return end
    if not list.account_type and not list.url:lower():match("^jdbc") then return end
    self.__instance:connect(list)
end

--[[
   execute sql statement. args is a map table,
   For input parameter,
        1) Its key - value structure is {parameter_name1 = value1, k2=v2...}
        2) The function would parse the sql to idendify the parameters with following rules:
            a) the text whose format is "&<key>", if args have matching items, then replace the text with keys's value
            b) the text whose format is ":<key>", use bind variable method, the binding datatype depends on the values' datatype
   For output parameter, then  {parameter_name1 = #<datatype_name1>, ...}, and datatype can be see for java.sql.Types
        The output parameters must be found in SQL text with :key format

   Both input or output parameter names are all case-insensitive

   returns: for the sql is a query stmt, then return the result set, otherwise return the affected rows(>=-1)
]]
local nanoTime=java.system.nanoTime
function db_core:call_sql_method(event_name,sql,method,...)
    if cfg.get("READONLY")=="on" then
        local root_cmd,sub_cmd=self.get_command_type(sql)
        local enabled=self.readonly_list[root_cmd]
        if not enabled then
            enabled=type(self.readonly_list[cfg.get("platform")])=="table" and self.readonly_list[cfg.get("platform")][root_cmd]
        end

        if sub_cmd then
            if type(enabled)=="table" then enabled=enabled[sub_cmd] end
            sub_cmd=" "..sub_cmd
        else
            sub_cmd=""
        end

        if enabled ~=true then
            env.raise('Command "'..root_cmd..sub_cmd..'" is disallowed in read-only mode!')
        end
    end
    local clock=nanoTime()
    local res,obj=pcall(method,...)
    clock=math.max(0,nanoTime()-clock-5000)
    self.dbMicrosecs=math.round(clock/1000)
    if res==false then
        if event_name=='ON_SQL_ERROR' then
            env.log_debug("db","SQL:",sql)
        end
        self:is_connect(nil,true)
        local info={db=self,sql=sql,error=tostring(obj):rtrim()}
        local code=''

        if obj.getErrorCode then
            local code,sqlstate=obj:getErrorCode(),obj:getSQLState()
            if code and not info.error:gsub("\n%s+at%s+.*$",""):find(code,1,true) then
                code="ERROR "..code.. '('..(sqlstate or 'nil')..')'..": "
                info.error=info.error:gsub("(Exception: )",'%1'..code,1)
            else
                code=''
            end
        end

        if event_name=='ON_SQL_ERROR' and obj.getCause then
            info.cause=tostring(obj:getCause():toString()):gsub("(Exception: )",'%1'..code,1)
        end
        env.log_debug('error',info.error)
        event(event_name,info)
        local showline,found=cfg.get("SQLERRLINE"),false
        if info and info.error and info.error~="" then
            for i=1,select('#',...) do
                local p=select(i,...)
                if __stmts[p]~=nil then __stmts[p]=nil end
            end
            if  info.sql and (not self:is_internal_call(info.sql)) then
                if showline~='off' and ((info.position or 0) > 1 or info.col or info.row) then
                    info.row,info.col=tonumber(info.row),tonumber(info.col)
                    local pos,sql=math.min(#info.sql,(tonumber(info.position) or 0)+1),info.sql..'\n'
                    local curr,row,col,done=0,0
                    sql=sql:gsub('[^\n]*\n',function(s)
                        if info.col then
                            row=row+1
                            if row==info.row then
                                if info.col > 0 then
                                    s=s..string.rep(' ',info.col-1)..'*$NOR$\n'
                                else
                                    local idx=0
                                    s=s..s:sub(1,-2):gsub('%S',function()
                                        idx=idx+1
                                        return idx<=80 and '~' or ' '
                                    end)..'$NOR$\n'
                                end
                                info.position=curr+info.col-1
                                found=true
                            end
                            if row>info.row then
                                return ''
                            end
                            curr=curr+#s
                            return s
                        elseif not done then
                            row=row+1
                            if curr+#s>=pos then
                                col=pos-curr
                                s=s..string.rep(' ',col-1)..'*$NOR$\n'
                                done=true
                                found=true
                            end
                            curr=curr+#s
                            return s
                        else
                            return ''
                        end
                    end)
                    info.sql,info.row,info.col=sql:sub(1,curr-1),info.row or row,info.col or col
                end
                if showline~='on' and not env.is_main_thread() and not found then
                    print('SQL: '..info.sql:gsub("\n",'\n     '))
                elseif not env.is_main_thread() or found then
                    local lineno=0
                    if found and env.history then env.history.set_current_line(info.row) end
                    if info.col then print(string.rep('-',106)) end
                    local fmt='\n'..(info.col and '|' or '')..'%s%5d|  '
                    print(('\n'..info.sql):gsub("\n([^\n]*)",
                        function(s) 
                            lineno=lineno+1;
                            if not info.col then
                                return fmt:format('',lineno)..s
                            elseif info.row and (info.row-lineno>15 or lineno>info.row+1) then
                                return ''
                            elseif info.row and lineno==info.row+1 then
                                return fmt:format('$ERRCOLOR$',info.col)..s..'\n'..string.rep('-',106)
                            end
                            return fmt:format('',lineno)..s
                        end):sub(2))
                end
            end
            for _,p in pairs{...} do
                if type(p)=='userdata' and tostring(p):find('Statement',1,true) then 
                    pcall(p.close,p)
                    break
                end
            end
            env.raise(info.error)
        end
    end
    return obj
end

function db_core:check_params(sql,prep,bind_info,params)
    local meta=self:call_sql_method('ON_SQL_ERROR',sql,prep.getParameterMetaData,prep)
    local sql_type=self.get_command_type(sql)
    if sql_type=='EXPLAIN' or sql_type=='DESC' or sql_type=='DESCRIBE' then return end
    local param_count=meta:getParameterCount()
    if param_count~=#bind_info then
        local errmsg="Parameters are unexpected, below are the detail:\nSQL:"..string.rep('-',80).."\n"..sql
        local hdl=env.grid.new()
        hdl:add({"Param Sequence","Param Name","Param Type","Param Value","Description"})
        for i=1,math.max(param_count,#bind_info) do
            local v=bind_info[i] or {}
            local res,typ=pcall(meta.getParameterTypeName,meta,i)
            typ=res and typ or v[4]
            local param_value=v[3] and params[v[3]]
            hdl:add{i,v[3],typ,type(param_value)=="table" and "OUT" or param_value,
             (#bind_info<i and "Miss Binding") or (param_count<i and "Extra Binding") or "Matched"}

        end
        errmsg=errmsg..'\n'..hdl:tostring()
        if errmsg then
            print(errmsg)
            env.raise("000-00000: ")
        end
    end
end

function db_core:parse(sql,params,prefix,prep,vname)
    local bind_info,binds,counter={},{},0
    local temp={}
    for k,v in pairs(params) do
        temp[type(k)=="string" and k:upper() or k]={k,v}
    end

    for k,v in pairs(temp) do
        params[v[1]]=nil
        params[k]=v[2]
    end

    prefix=(prefix or ':')

    local func,typeid,value,varname,typename=1,2,2,3,4
    sql=sql:gsub('%f[%w_%$'..prefix..']'..prefix..'([%w_%$]+)',function(s)
            local k,s = s:upper(),prefix..s
            local v= params[k]
            if not v then return s end
            counter=counter+1;
            local args,typ={},nil
            if type(v) =="table" and type(params[k][2])=='table' then
                table.insert(params[k][2],counter)
                typ=v[3]
                args={'registerOutParameter',db_Types[v[3]].id}
            elseif type(v)=="number" then
                typ='NUMBER'
                args={db_Types:set(typ,v)}
            elseif type(v)=="boolean" then
                typ='BOOLEAN'
                args={db_Types:set(typ,v)}
            elseif type(v)~='string' then
                counter=counter-1
                return s
            elseif v:sub(1,1)=="#" then
                typ=v:upper():sub(2)
                params[k]={'#',{counter},typ}
                if not db_Types[typ] then
                    env.raise("Cannot find '"..typ.."' in java.sql.Types!")
                end
                args={'registerOutParameter',db_Types[typ].id}
            else
                typ='VARCHAR'
                args={db_Types:set(typ,v)}
            end
            args[varname],args[typename]=k,typ
            bind_info[#bind_info+1]=args
            if vname==':' then
                return ':'..counter
            else            
                return '?'
            end
        end)
   
    --if sql:find('%%%-%.%d+s') then print(sql) end
    if not prep then prep=self:call_sql_method('ON_SQL_ERROR',sql,self.conn.prepareCall,self.conn,sql,1003,1007,1) end

    self:check_params(sql,prep,bind_info,params)

    if #bind_info==0 then return prep,sql,params end

    for k,v in ipairs(bind_info) do
        prep[v[func]](prep,k,v[value])
        local name=v[varname]
        if binds[name] and type(binds[name][2])=="table" then
            table.insert(binds[name][2],k)
        else
            local inout=type(params[name])=='table' and params[name][1]=='#' and '#' or '$'
            binds[name]={inout,{k},v[typename],v[func],v[value]}
        end
    end
    env.log_debug("parse","Standard-Params:",table.dump(binds))
    return prep,sql,binds
end

function db_core:abort_statement()
    --print('abort_stmt')
    if self.current_statement then
        self.current_statement:cancel()
        self.current_statement=nil
    end
end

function db_core:exec_cache(sql,args,description)
    self:assert_connect()
    local params,cache={},nil
    for k,v in pairs(args or {}) do
        if type(k)=="string" then params[k:upper()] = v end
    end
    
    if sql~='close' then
        sql=event("BEFORE_DB_EXEC",{self,sql,args or {},params or {},true}) [2]
        if type(sql)~="string" then
            return sql
        end
        cache=self.__preparedCaches[sql]
    end

    if not self.__preparedCaches or not self.__preparedCaches.__list then
        self.__preparedCaches={__list={}}
    end

    local prep,org,params,_sql
    if not cache or is_closed(cache[1]) then
        org=table.clone(args)
        if type(description)=="string" and description~='' then
            cache=self.__preparedCaches.__list[description]
            if cache then
                env.log_debug("DB","Recompiling "..(description or 'SQL'))
                pcall(cache[1].close,cache[1])
                for k,v in pairs(self.__preparedCaches) do
                    if cache==v then
                        self.__preparedCaches[k]=nil
                        break
                    end
                end

                for k,v in pairs(self.__preparedCaches.__list) do
                    if cache==v then
                        self.__preparedCaches.__list[k]=nil
                        break
                    end
                end
            end
            self.__preparedCaches.__list[description]=nil
            if sql=='close' then return end
        end
        prep,_sql,params=self:parse(sql,org)
        cache={prep,org,params}
        self.__preparedCaches[sql]=cache
        if type(description)=="string" and description~='' then
            self.__preparedCaches.__list[description]=cache
        end
        env.log_debug("DB","Caching "..(description or 'SQL')..":")
        env.log_debug("DB",sql)
        self.log_param(params)
    else
        prep,org,params=table.unpack(cache)
        for k,n in pairs(args) do
            k=type(k)=="string" and k:upper() or k
            local param,typ=params[k],nil
            if param and org[k]~=n and tostring(n):sub(1,1)~='#' then
                local idx=param[6] or param[2]
                local method=param[4]
                if method:find('setNull',1,true) and n~=nil and n~='' then
                    if type(n)=='boolean' then
                        typ='setBoolean'
                    elseif type(n)=="number" then
                        typ='setDouble'
                    elseif type(n)=='string' and #n>32000 then
                        typ='setStringForClob'
                    else
                        typ='setString'
                    end
                    method=method:gsub('setNull',typ)
                elseif not method:find('setNull',1,true) and (n==nil or n=='') then
                    typ,n=self.db_types:set("VARCHAR",nil)
                    method=typ..(method:match('AtName') or '')
                end
                if type(idx)=='table' then
                    for _,pos in ipairs(idx) do
                        prep[method](prep,pos,n)
                    end
                else
                    prep[method](prep,idx,n)
                end
                org[k],param[5]=n,n
            end
        end 
    end
    args._description=description and ('('..description..')') or ''

    return self:internal_call(prep,args,table.clone(params),sql),cache
end

function db_core:close_cache(description)
    local is_connect=self:is_connect()
    if description=='ALL' then
        for desc,cache in pairs(self.__preparedCaches.__list) do
            if is_connect and type(cache[1])=='userdata' then
                pcall(cache[1].close,cache[1])
            end
            self.__preparedCaches={__list={}}
        end
    elseif is_connect then
        self:exec_cache('close',nil,description)
    end
end

function db_core.log_param(params)
    if cfg.get('debug')=='DB' or cfg.get('debug')=='ALL' then
        local tab={{'Bind Index','In/Out','Name','Data Type','Bind Method','Bind Value'}}
        for k,v in pairs(params) do
            if type(v)=='table' and v[1] then
                tab[#tab+1]={
                    (v[6] and v[6]..',' or  '')..table.concat(type(v[2])~='table' and {v[2]} or v[2]),
                    v[1]=='$' and 'IN' or v[6] and 'IN,OUT' or 'OUT',
                    k,
                    v[3],
                    (v[4]==nil and '' or v[4])..(v[4]:find('setNull',1,true) and ('('..v[5]..')') or ''),
                    v[4]:find('setNull',1,true) and '' or v[5]==nil and '' or v[5]
                }
            end
        end
        if #tab>1 then
            grid.print(tab,true,nil,nil,nil,'[DB] Parameters:','\n')
        end
    end
end

local collectgarbage,gc=collectgarbage,java.system.gc
local vertical_pattern,verticals=env.VERTICAL_PATTERN,nil
local DDL={CREATE=1,ALTER=1,DROP=1}

function db_core:exec(sql,args,prep_params,src_sql,print_result)
    local is_not_prep=type(sql)~="userdata"
    local is_internal=self:is_internal_call(sql)
    local is_timing = is_not_prep and not is_internal and cfg.get("TIMING")=="on"
    if is_not_prep and sql:sub(1,512):find('/*DBCLI_EXEC_CACHE*/',1,true) then
        return self:exec_cache(sql,args,prep_params)
    end
    self.current_statement=nil
    local clock,ela,exe,caches=os.timer()

    if is_not_prep and not is_internal then
        db_core.__start_clock=clock
    end

    local params,prep={},nil
    args=type(args)=="table" and args or {args}
    for k,v in pairs(args) do
        if type(k)=="string" then
            params[k:upper()]=v
        else
            params[tostring(k)]=v
        end
    end
    
    self:assert_connect()
    local autocommit=cfg.get("AUTOCOMMIT")
    if self.autocommit~=autocommit then
        if self.autocommit=="on" then self.conn:commit() end
        self.conn:setAutoCommit(autocommit=="on" and true or false)
        self.autocommit=autocommit
    end
    
    verticals,env.VERTICALS=env.VERTICALS or self.VERTICALS
    local tmp_sql
    if is_not_prep then
        sql=sql:sub(1,-128)..sql:sub(-127):gsub(vertical_pattern,
                function(s) verticals=tonumber(s) or cfg.get("printsize");return '' end)
        sql=event("BEFORE_DB_EXEC",{self,sql,args or {},params or {},is_internal}) [2]
        if type(sql)~="string" then
            return sql
        end

        prep,sql,params=self:parse(sql,params)
        local param_count = 0
        for _,_ in pairs(params) do
            param_count=1
        end

        if param_count==0 then
            prep:close()
            prep=self.conn:createStatement()
            tmp_sql=sql
        else
            prep:setEscapeProcessing(false)
        end
        caches=__stmts[prep] or {}
        caches.verticals=verticals
        caches.count,__stmts[prep]=0,caches
        prep:setFetchSize(cfg.get("FETCHSIZE"))
        prep:setQueryTimeout(cfg.get("SQLTIMEOUT"))
        self.current_statement=prep
        self.log_param(params)
    else
        local desc ="PreparedStatement"..(args._description or "")
        prep,sql,params=sql,src_sql or desc,prep_params or {}
        if not desc:upper():find("INTERNAL") then
            env.log_debug("db","Cursor:",sql)
        else
            env.log_debug("db","Cursor:",desc)
        end
    end

    local is_query=nil
    if self.async_coroutine~=nil then
        self:call_sql_method('ON_SQL_ERROR',sql,loader.asyncExecuteStatement,loader,prep,tmp_sql)
        local func=type(self.async_coroutine)=='thread' and coroutine.yield or self.async_coroutine
        func(false)
        while is_query==nil do
            is_query=self:call_sql_method('ON_SQL_ERROR',sql,loader.getAsyncExecuteResult,loader)
            func(is_query~=nil)
            env.sleep(0.003,true)
        end
         self.async_coroutine=nil
    else 
        is_query=self:call_sql_method('ON_SQL_ERROR',sql,loader.setStatement,loader,prep,tmp_sql) 
    end
    if is_not_prep then
        env.log_debug("db","SQL:",sql)
    end
    exe,clock=self.dbMicrosecs*1e-6,os.timer()
    local is_output,index,typename=1,2,3
    local cleans={}
    local function process_result(rs,is_print)
        if not rs then return end
        __source[rs]=sql
        if print_result==true and is_print~=false then
            cleans[#cleans+1]=rs
            self.resultset:print(rs,self.conn,nil,verticals,false)
        elseif caches then
            __stmts[rs]=verticals
            caches[#caches+1]=rs
        end
        return rs
    end

    if event then event("ON_DB_EXEC",{self,sql,args,nil,params}) end
    for k,v in pairs(params) do
        if type(v) == "table" and v[is_output] == "#"  then
            if type(v[index]) == "table" then
                local res
                for _,idx in ipairs(v[index]) do
                    local res1=db_Types:get(idx,v[typename],prep,self.conn) or res
                    if res1~=nil then res=res1 end
                end
                params[k]=res or db_core.NOT_ASSIGNED
            else
                params[k]=db_Types:get(v[index],v[typename],prep,self.conn) or db_core.NOT_ASSIGNED
            end
            if type(params[k])=="userdata" and params[k].close then
                process_result(params[k],false)
            end
        end
    end

    local outputs={}

    for k,v in pairs(args) do
        if type(v)=="string" and v:sub(1,1)=="#" then
            args[k]=params[tostring(k):upper()]
            if type(args[k])=='string' and args[k]:sub(1,13)=='base64encode:' then
                local pieces=args[k]:sub(14,256):match('^[0-9a-zA-Z+/=]+')
                if pieces and #pieces>=64 then
                    pieces=args[k]:sub(14):split('\n')
                    args[k]=loader:Base64ZlibToText(pieces);
                end
            end
            outputs[k]=true
        end
    end

    --close statments
    local params1=nil
    local result={is_query and process_result(prep:getResultSet()) or prep:getUpdateCount()}
    while true do
        --2 = Statement.KEEP_CURRENT_RESULT
        params1,is_query=pcall(prep.getMoreResults,prep,2)
        if not params1 then break end
        if result[1]==-1 then table.remove(result,1) end
        result[#result+1]=is_query and process_result(prep:getResultSet()) or prep:getUpdateCount()
        if result[#result]==-1 then result[#result]=nil;break end
    end
    self.current_statement=prep

    if event then event("AFTER_DB_EXEC",{self,sql,args,result,params}) end

    if is_not_prep then self:clearStatements() end
    for _,rs in ipairs(cleans) do
        self.resultset:close(rs)
    end
    
    for k,v in pairs(outputs) do
        if args[k]==db_core.NOT_ASSIGNED then args[k]=nil end
    end

    ela=os.timer()-clock+exe
    if is_timing then 
        print(string.format("Elapsed: %.3f secs  Executed: %.3f secs\n",ela,exe))
    elseif db_core.__start_clock and (not is_not_prep or is_internal) then
        db_core.__start_clock=db_core.__start_clock+ela
    end
    return #result==1 and result[1] or result
end

local prep_test_connection
function db_core:is_connect(recursive,test_sql)
    local is_conn=type(self.conn)=='userdata'
    local is_closed=not is_conn or not self.conn.isClosed or self.conn:isClosed()
    if not is_closed and is_conn and test_sql==true and prep_test_connection then
        local done,err=pcall(prep_test_connection.execute,prep_test_connection)
        if not done then
            is_closed=true 
        end
    end
    if is_closed then
        table.clear(__stmts)
        table.clear(__source)
        self.__preparedCaches={}
        self.props={privs={}}
        env._CACHE_PATH=env.join_path(env._CACHE_BASE,'')
        if self.conn~=nil and recursive~=true then self:disconnect(false) end
        return false
    end
    return true
end

function db_core:assert_connect()
    env.checkerr(self:is_connect(),2,"%s database is not connected!",env.set.get("database"):initcap())
end

function db_core:internal_call(sql,args,prep_params,org_sql,print_result)
    self.internal_exec=true
    --local exec=self.super.exec or self.exec
    local succ,result=pcall(self.exec,self,sql,args,prep_params,org_sql,print_result)
    self.internal_exec=false
    if not succ then error(result) end
    return result
end

function db_core:is_internal_call(sql)
    if cfg.get('internal')=='on' or self.internal_exec then return true end
    if type(sql)=="userdata" then return true end
    return sql and sql:sub(1,256):find("INTERNAL_DBCLI_CMD",1,true) and true or false
end

function db_core:print_result(rs,sql,verticals)
    if type(rs)=='userdata' then
        return self.resultset:print(rs,self.conn,nil,verticals)
    elseif type(rs)=='table' then
        for k,v in ipairs(rs) do
            if type(v)=='userdata' then
                self.resultset:print(v,self.conn,nil,verticals)
            else
                print(v)
            end
        end
        return
    end
    self.print_feed(sql,rs)
end


--the connection is a table that contain the connection properties

function db_core:connect(attrs,data_source)
    env.log_debug("connect",table.dump(attrs))
    if not self.driver then
        self.driver= java.require("java.sql.DriverManager")
    end
    if attrs.driverClassName then java.require('java.lang.Class',true):forName(attrs.driverClassName) end

    env.log_debug("db","Start connecting:\n",attrs)
    attrs.account_type="database"

    local url=attrs.url
    env.checkerr(url,"'url' property is not defined !")

    self:disconnect(false)
    local props = java.new("java.util.Properties")

    for k,v in pairs(attrs) do
        if type(v)=='string' then props:put(k,v) end
    end
    self.login_alias=env.login.generate_name(attrs.jdbc_alias or url,attrs)
    if event then event("BEFORE_DB_CONNECT",self,attrs.jdbc_alias or url,attrs) end
    local err,res,proxy

    proxy=url:match("[?&]proxy=[^& ]+")
    if proxy then
        url=url:replace(proxy,'')
        proxy=proxy:sub(2)
        local addr,port=proxy:match('^proxy=(.+):(%d+)%s*$')
        env.checkerr(addr,'Invalid pattern for proxy paramter: '..proxy)
        proxy_type=addr:lower():find('^http') and 'http' or 'socks'
        set_proxy(addr,port)
    elseif proxy_type then
        set_proxy(nil,nil)
    end
    if data_source then
        for k,v in pairs{setURL=url,
                         setUser=attrs.user,
                         setPassword=attrs.password,
                         setConnectionProperties=props} do
            if data_source[k] then data_source[k](data_source,v) end
        end
        --err,res=pcall(loader.asyncCall,loader,data_source,'getConnection')
        err,res=pcall(loader.getConnection,loader,data_source)
    else
        --err,res=pcall(loader.asyncCall,loader,self.driver,'getConnection',url,props)
        err,res=pcall(loader.getConnection,loader,url,props)
    end
    --set_proxy(proxy_type,"","")

    env.checkerr(err,tostring(res))

    self.conn=res
    
    if type(res)~="userdata" or not self:is_connect() then
        self.conn=nil
        env.raise("Unable to connect to database, connection !")
    end
    env.set_prompt('db','SQL',nil,2)
    self.autocommit=cfg.get("AUTOCOMMIT")
    self.conn:setAutoCommit(self.autocommit=="on" and true or false)
    self.last_login_account=attrs
    if event then
        event("TRIGGER_CONNECT",self,attrs.jdbc_alias or url,attrs)
        event("AFTER_DB_CONNECT",self,attrs.jdbc_alias or url,attrs)
    end
    table.clear(__stmts)
    table.clear(__source)
    self.__preparedCaches={}
    self.properties={}

    local prop={self.conn['getProperties'],self.conn['getServerSessionInfo']}

    for _,p in pairs(prop) do
        local rtn,props=pcall(p,self.conn)
        if rtn and props then
            for k,v in java.pairs(props) do
                self.properties[k]=v
            end
        end
    end
    pcall(self.conn.setReadOnly,self.conn,cfg.get("READONLY")=="on")
    
    prep_test_connection = self.conn:prepareStatement(self.test_connection_sql)
    return self.conn,attrs
end

function db_core:reconnnect()
    if self.last_login_account then
        self:connect(self.last_login_account)
    end
end

function db_core:clearStatements(is_force)
    local counter=0
    if is_force~=true then
        for prep,caches in pairs(__stmts) do
            if type(caches)=='table' then
                for j=#caches,1,-1 do
                    if is_closed(caches[j]) then table.remove(caches,j) end
                end

                if #caches<1 then
                    close(prep)
                    __stmts[prep],counter=nil,1
                else
                    caches.count=caches.count+1
                    if caches.count >= cfg.get('SQLCACHESIZE') then
                        close(prep)
                        __stmts[prep],counter=nil,1
                    end
                end
            elseif is_closed(prep) then
                close(prep)
                __stmts[prep],counter=nil,1
            end
        end
    else
        counter=1
        for prep,caches in pairs(__stmts) do
            close(prep)
        end
        table.clear(__stmts)
    end

    if counter>1 then
        --collectgarbage("collect")
        gc(system) 
    end
end

--
function db_core:query(sql,args,prep_params)
    self:exec(sql,args,prep_params,nil,true)
end

--if the result contains more than 1 columns, then return an array, otherwise return the value of the 1st column
function db_core:get_value(sql,args,null_value)
    local result = self:internal_call(sql,args)
    if not result or type(result)=="number" then
        return result
    elseif type(result)=='table' then
        local rs,rtn={},nil
        for k,r in ipairs(result) do
            if type(r)=='userdata' then
                self.resultset:fetch(r,self.conn,null_value)
                rtn=self.resultset:fetch(r,self.conn,null_value)
                if rtn ~= nil then
                    rs[#rs+1]=type(rtn)=='table' and #rtn==1 and rtn[1] or rtn
                end
            else
                rtn=r
            end
        end
        if #rs==1 then 
            return rs[1]
        elseif #rs==0 then
            return rtn
        end
        return rs
    end
    --bypass the titles
    self.resultset:fetch(result,self.conn,null_value)
    local rtn=self.resultset:fetch(result,self.conn,null_value)
    self.resultset:close(result)
    if type(rtn)~="table" then
        return rtn
    end
    return #rtn==1 and rtn[1] or rtn
end

function db_core:get_rows(sql,args,count,null_value)
    local result = self:internal_call(sql,args)
    if not result or type(result)=="number" then
        return result
    elseif type(result)=='table' then
        local rs,rtn={},nil
        for k,r in ipairs(result) do
            if type(r)=='userdata' then
                rs[#rs+1]=self.resultset:rows(r,count or -1,null_value or '')
            else
                rtn=r
            end
        end
        if #rs==1 then 
            return rs[1]
        elseif #rs==0 then
            return rtn
        end
        return rs
    end
    return self.resultset:rows(result,count or -1,null_value or '')
end

function db_core:grid_call(tabs,rows_limit,args,is_cache)
    local db_call=self.grid_db_call
    local rs_idx={declare=tabs.declare}
    local function parse_sqls(tabs)
        local result={}
        for k,v in ipairs(tabs) do result[k]=v end
        for i=#result,1,-1 do
            local tab=result[i]
            if type(tab) == "table" then
                result[i]=parse_sqls(tab,rows_limit)
            elseif type(tab) ~= "string" then
                env.raise("Unexpected table element, string only:"..tostring(tab))
            else
                local grid_cfg
                tab,grid_cfg=env.grid.get_config(tab)
                local key=tab:trim():upper():gsub('^[:&]','')
                if env.var.inputs[key] then 
                    tab=env.var.inputs[key]
                    if type(tab)=='userdata' then tab=self.resultset:rows(tab,rows_limit,nil,true) end
                    if type(tab)=='table' then
                        tab={rs=tab,grid_cfg=grid_cfg}
                        env.var.inputs[key]=tab.rs
                    end
                    grid_cfg._is_fetched=true
                    result[i]=tab
                end
                if type(tab)=='string' and #tab>1 then
                    grid_cfg._is_result=true
                    result[i]={grid_cfg=grid_cfg,sql=tab,index=i}
                    table.insert(rs_idx,1,result[i])
                end
            end
        end
        return result
    end
    
    --execute all SQLs firstly, then fetch later
    local function fetch_result(tabs)
        for k=#tabs,1,-1 do
            local v=tabs[k]
            if type(v)=="table" then
                local rs=v.rs
                if not rs and not v.sql then 
                    tabs[k]=fetch_result(v)
                elseif v.sql and type(rs)~="table" and type(rs)~="userdata" then
                    table.remove(tabs,k)
                elseif v.grid_cfg and v.grid_cfg._is_fetched then
                    tabs[k]=rs
                    for a,b in pairs(v.grid_cfg or {}) do tabs[k][a]=b end
                elseif type(rs)=="table" then
                    local tab={}
                    for x,y in ipairs(rs) do 
                        tab[x]=self.resultset:rows(y,rows_limit,nil,true)
                        for a,b in pairs(v.grid_cfg) do tab[x][a]=b end
                    end
                    tabs[k]=tab
                else
                    tabs[k]=self.resultset:rows(rs,rows_limit,nil,true)
                    for a,b in pairs(v.grid_cfg or {}) do tabs[k][a]=b end
                end
                v.rs=nil
            elseif type(v)~='string' or #v~=1 then
                table.remove(tabs,k)
            end
        end
        return tabs
    end

    local result=parse_sqls(tabs)
    if type(db_call)=='function' then
        db_call(self,rs_idx,args,is_cache)
    else
        local clock=os.timer()
        for idx,info in ipairs(rs_idx) do
            info.rs=self:internal_call(info.sql,args)
        end
        self.grid_cost=os.timer()-clock
    end

    return fetch_result(result)
end


function db_core:grid_print(sqls)
    env.checkhelp(sqls)
    if not sqls:find('^[%{%[]') then
        sqls=(sqls:sub(-1)=='}' and '{' or '[')..sqls
    end
    local grid_cfg=table.totable(sqls)
    env.checkerr(type(grid_cfg)=="table", "Target input string is not a valid table.")
    local tabs=self:grid_call(grid_cfg,cfg.get("printsize"),{})
    env.grid.merge(tabs,true)
end

function db_core:set_feed(value)
    self.feed=value
end

function db_core:commit()
    if self.conn then
        pcall(self.conn.commit,self.conn)
        self.print_feed("COMMIT")
    end
end

function db_core:rollback()
    if self.conn then
        pcall(self.conn.rollback,self.conn)
        self.print_feed("ROLLBACK")
    end
end

local exp=java.require("com.opencsv.ResultSetHelperService")
local csv=java.require("com.opencsv.CSVWriter")
local cparse=java.require("com.opencsv.CSVParser")
local sqlw=java.require("com.opencsv.SQLWriter")

local function set_param(name,value)
    if name=="FEED" or name=="AUTOCOMMIT" then
        return value:lower()
    elseif name=="READONLY" then
        value=value:lower()
        if env.getdb():is_connect() then
            env.getdb().conn:setReadOnly(value=="on")
        end

        if value=='on' then
            env.set_title("ReadOnly: "..value)
        else
            env.set_title("")
        end

        return value
    elseif name=="ASYNCEXP" then
        return value and tostring(value):lower()=="true" and true or false
    elseif name=="CSVSEP" then
        env.checkerr(#value==1,'CSV separator can only be one char!')
        cparse.DEFAULT_SEPARATOR=value:byte()
        return value
    elseif name=='PROMPTEXP' or name=='INTERNAL' then
        return value:lower()
    end

    return tonumber(value)
end

local function print_export_result(filename,start_clock,counter)
    local str=""
    if start_clock then
        counter = (counter and (counter..' rows') or 'Data')..' exported'
        str=counter..' in '..math.round(os.timer()-start_clock,3)..' seconds. '
    end
    print(str..'Result written to file '..filename)
end

function db_core:sql2file(filename,sql,method,ext,...)
    local clock,counter,result
    if sql then
        sql=type(sql)=="string" and env.var.get_input(sql:upper()) or sql
        if type(sql)~='string' then
            env.checkerr(not sql:isClosed(),"Target ResultSet is closed!")
            result=sql
        else
            sql=env.COMMAND_SEPS.match(sql)
            result=self:internal_call(sql)
        end

        if ext and filename:lower():match("%.gz$") and not filename:lower():match("%."..ext.."%.gz$") then
            filename=filename:gsub("[gG][zZ]$",ext..".gz")
        end
    end

    if cfg.get('PROMPTEXP')=='on' then
        if method~='CSV2SQL' then
            exp.RESULT_FETCH_SIZE=tonumber(env.ask("Please set fetch array size",'10-100000',exp.RESULT_FETCH_SIZE))
        end
        if method:find("SQL",1,true) then
            sqlw.maxLineWidth=tonumber(env.ask("Please set line width","100-32767",sqlw.maxLineWidth))
            sqlw.COLUMN_ENCLOSER=string.byte(env.ask("Please define the column name encloser","^%W$",'"'))
        end
        if method:find("CSV",1,true) then
            local quoter=string.byte(env.ask("Please define the field encloser",'^.$','"'))
            cparse.DEFAULT_QUOTE_CHARACTER=quoter
            cfg.set("CSVSEP",env.ask("Please define the field separator",'^[^'..string.char(quoter)..']$',','))
        end
    else
        exp.RESULT_FETCH_SIZE=5000
    end

    local file=io.open(filename,"w")
    env.checkerr(file,"File "..filename.." cannot be accessed because it is being used by another process!")
    file:close()
    if type(result)=="table" then
        for idx,rs1 in pairs(result) do
            if type(rs1)=="userdata" then
                local file=filename..tostring(idx)
                print("Start to extract result into "..file)
                clock,counter=os.timer(),loader[method](loader,rs1,file,...)
                print_export_result(file,clock,counter)
            end
        end
    else
        print("Start to extract result into "..filename)
        clock,counter=os.timer(),loader[method](loader,result,filename,...)
        print_export_result(filename,clock,counter)
    end
    self:clearStatements(true)
end

db_core.source_objs={
    TRIGGER=1,
    TYPE=1,
    PACKAGE=1,
    PROCEDURE=1,
    FUNCTION=1,
    DECLARE=1,
    BEGIN=1,
    JAVA=1,
    AND=1,
    DO=1,
    DEFINER=1,
    EVENT=1}

function db_core.check_completion(cmd,other_parts,stmt)
    --alter package xxx compile ...
    --`other_parts` is the newly typed line, `stmt` the previously accumulated
    --lines. Probe only the tail first: COMMAND_SEPS.match inspects just the last
    --32 bytes, so a suffix of the statement gives the identical index without
    --rebuilding the whole text. Most lines of a big multi-line statement carry no
    --terminator, so this keeps the per-line cost O(tail) instead of O(statement)
    --and turns an N-line paste from quadratic into linear time.
    local probe=other_parts
    if stmt and #probe<32 then
        local i=#stmt
        if i==0 then
            probe='\n'..probe
        else
            while #probe<32 and i>=1 do
                probe=stmt[i]..'\n'..probe
                i=i-1
            end
        end
    end
    local _,_,index=env.COMMAND_SEPS.match(probe)
    if index==0 then return false,other_parts end

    local prev=""
    if stmt then prev=table.concat(stmt,'\n')..'\n' end
    local full=prev..other_parts
    local match,typ,idx=env.COMMAND_SEPS.match(full)
    local tail=#prev+1
    if idx==1 and typ~=';' then return true,match:sub(tail) end
    --get_command_type only inspects the first 1024 bytes, so slice the head to
    --avoid copying a multi-MB statement that is about to be terminated anyway.
    local action,obj=db_core.get_command_type(cmd..' '..full:sub(1,1024))
    local inline=action=="WITH" and (obj=='FUNCTION' or obj=='PROCEDURE')
    if idx==1 and action~="SELECT" and (db_core.source_objs[cmd] or db_core.source_objs[obj:upper()]) then
        if inline then 
            if match:match('%s+[eE][nN][dD]%s*;%s*[sS][Ee][Ll][eE][cC][tT]%s+') then
                return true,match:sub(tail)
            else
                return false,other_parts
            end
        elseif action=='WITH' then
            return true,match:sub(tail)
        end
        local pattern=db_core.source_obj_pattern
        if not pattern then return false,other_parts end
        local patterns=type(pattern)=='table' and pattern or {pattern}
        
        for _,pattern in ipairs(patterns) do
            if match:sub(-128):match(pattern..'$') then
                return true,match:sub(tail)
            end
        end
        return false,other_parts
    end

    if inline then match=match:gsub('[%s;/]+$','') end
    return true,match:sub(tail)
end

function db_core:resolve_expsql(sql)
    self.EXCLUDES=nil
    self.REMAPS=nil
    if type(sql)~="string" then return sql end
    local args=env.parse_args(3,sql)
    if #args<2 then return sql end
    for i=2,1,-1 do
        if args[i]:lower():sub(1,2)=="-e" then
            self.EXCLUDES=args[i]:sub(3):gsub('^"(.*)"$','%1')
            table.remove(args,i)
        elseif args[i]:lower():sub(1,2)=="-r" then
            local remap=args[i]:sub(3):gsub('^"(.*)"$','%1')
            self.REMAPS={}
            while true do
                local k,v,v1=remap:match("([%w%$#%_]+)=(.*)")
                if k then
                    v1,remap=v:match("^(.-),([%w%$#%_]+=.*)")
                    table.insert(self.REMAPS,k..'='..(v1 or v):gsub(',+$',''))
                    if not v1 then break end
                else
                    break
                end
            end
            table.remove(args,i)
       end;
    end
    return table.concat(args," ")
end

function db_core:sql2sql(filename,sql)
    env.checkhelp(sql)
    sql=self:resolve_expsql(sql)
    self:sql2file(env.resolve_file(filename,{'sql','zip','gz'}),sql,'ResultSet2SQL','sql',self.sql_export_header,cfg.get("ASYNCEXP"),self.EXCLUDES,self.REMAPS)
end

function db_core:sql2csv(filename,sql)
    env.checkhelp(sql)
    sql=self:resolve_expsql(sql)
    filename=env.resolve_file(filename,{'csv','zip','gz'})
    self:sql2file(filename,sql,'ResultSet2CSV','csv',self.sql_export_header,cfg.get("ASYNCEXP"),self.EXCLUDES,self.REMAPS)
end

function db_core:csv2sql(filename,src)
    env.checkhelp(src)
    filename=env.resolve_file(filename,{'sql','zip','gz'})
    local table_name=filename:match('([^\\/]+)%.%w+$')
    local _,rs=pcall(self.exec,self,'select * from '..table_name..' where 1=2')
    if type(rs)~='userdata' then rs=nil end
    src=self:resolve_expsql(src)
    src=env.resolve_file(src)
    self:sql2file(filename,rs,'CSV2SQL','sql',src,self.sql_export_header,self.EXCLUDES,self.REMAPS)
end

function db_core:load_config(db_alias,props)
    local file=env.join_path(env.WORK_DIR,'data','jdbc_url.cfg')
    local f=io.open(file,"a")
    if f then f:close() end
    local config,err=env.loadfile(file)
    env.checkerr(config,err)
    config=config()
    config=config and config[self.type]
    if not config then return end
    props=props or {}
    local url_props
    for alias,url in pairs(config) do
        if type(url)=="table" then
            if alias:upper()==(props.jdbc_alias or db_alias:upper())  then
                url_props=url
                props.jdbc_alias=alias:upper()
            end
            config[alias]=nil
        end
    end
    self:merge_props(config,props)

    --In case of <db_alias> is defined in jdbc_url.cfg
    if url_props then props=self:merge_props(url_props,props) end

    if props.driverClassName then java.system:setProperty('jdbc.drivers',props.driverClassName) end
    return props
end

function db_core:merge_props(src,target)
    if type(src)~='table' then return target end
    for k,v in pairs(src) do
        if type(v)=="string" and (v:lower()=="nil" or v:lower()=="null") then v=nil end
        target[k]=v
    end
    return target
end

local function load_titles()
    local title={}
    for _,n in ipairs{"STARTTIME","ENDTIME"} do
        if env.var.inputs[n] and env.var.inputs[n]~="" then
            title[#title+1]=n:lower().."="..env.var.inputs[n]
        end
    end
    env.set_title(table.concat(title,'   '))
end

function db_core:disconnect(feed)
    if self.conn then
        loader:closeWithoutWait(self.conn)
        self.conn=nil
        prep_test_connection=nil
        env.set_prompt(nil,nil,nil,2)
        env.set_title("",nil,self.__class.__className)
        load_titles()
        set_proxy(nil,nil)
        event("ON_DB_DISCONNECTED",self)
        if feed~=false then print("Database disconnected.") end
    end
end

function db_core:set_time(name,value)
    if value~='' then
        if self.check_datetime then
            self:assert_connect()
            value=self:check_datetime(value) or value
        end
        print("Default",name,"set as",value)
    end
    env.var.setInputs(name,value)
    load_titles()
    return value
end

function db_core:__onload()
    self.root_dir=(self.__class.__className):gsub('[^\\/]+$','')
    local jars
    if type(self.get_library)=="function" then
        local libdir=self:get_library()
        if type(libdir)=="string" and os.exists(libdir) then
            jars=os.list_dir(libdir,"jar")
        elseif type(libdir)=="table" then
            jars=libdir
            for i=#jars,1,-1 do
                if not os.exists(jars[i]) then
                    table.remove(jars,i)
                end
            end
        end
    end

    if jars==nil or #jars==0 then
        jars=os.list_dir(self.root_dir,"jar")
    end

    for _,file in ipairs(jars) do
        java.loader:addPath(type(file)=="string" and file or file.fullname)
    end

    if #jars==0 then 
        env.warn("Cannot find JDBC library in '%s', you will not be able to connect to any database.",self.root_dir)
        if self.JDBC_ADDRESS then
            env.warn("Please download and copy it from %s which should be compatible with JRE %s",self.JDBC_ADDRESS,java.system:getProperty('java.vm.specification.version'))
        end
    end

    local txt="\nRefer to 'set expPrefetch' to define the fetch size of the statement which impacts the export performance."
    txt=txt..'\n   -e: format is "-e<column1>[,...]"'
    txt=txt..'\n   -r: format is "-r<column1>=<expression>[,...]"'
    txt=txt..'\nOther examples:'
    txt=txt..'\n    1. sql2csv  user_objects.zip select * from user_objects;'
    txt=txt..'\n    2. sql2file user_objects.zip select * from user_objects;'
    txt=txt..'\n    3. csv2sql  user_objects.zip c:\\user_objects.csv'
    txt=txt..'\n    4. sql2csv  user_objects -e"object_id,object_type" select * from user_objects where rownum<10'
    txt=txt..'\n    5. sql2file user_objects -r"object_id=seq_obj.nextval,timestamp=sysdate" select * from user_objects where rownum<10'
    txt=txt..'\n    6. set verify off;'
    txt=txt..'\n       var x refcursor;'
    txt=txt..'\n       exec open :x for select * from user_objects where rownum<10;'
    txt=txt..'\n       sql2csv user_objects x;'
    env.var.setInputs('STARTTIME','')
    env.var.setInputs('ENDTIME','')
    cfg.init("PRINTSIZE",1000,set_param,"db.query","Max rows to be printed for a select statement",'1-10000')
    cfg.init({"FETCHSIZE","ARRAY","ARRAYSIZE"},3000,set_param,"db.query","Rows to be prefetched from the resultset, 0 means auto.",'0-32767')
    cfg.init("SQLTIMEOUT",0,set_param,"db.core","The max wait time(in second) for a single db execution",'0-86400')
    cfg.init({"FEED","FEEDBACK"},'on',set_param,"db.core","Detemine if need to print the feedback after db execution",'on,off')
    cfg.init("INTERNAL",'off',set_param,"db.core","Controls whether the comming SQLs are internal SQLs",'on,off')
    cfg.init("AUTOCOMMIT",'off',set_param,"db.core","Detemine if auto-commit every db execution",'on,off')
    cfg.init("SQLCACHESIZE",40,set_param,"db.core","Number of cached statements in JDBC",'5-500')
    cfg.init("ASYNCEXP",true,set_param,"db.export","Detemine if use parallel process for the export(SQL2CSV and SQL2FILE)",'true,false')
    cfg.init("SQLERRLINE",'auto',nil,"db.core","Also print the line number when error SQL is printed",'on,off,auto')
    cfg.init("NULL","",nil,"db.core","Define the display value for NULL value")
    cfg.init({"TIMING","TIMI"},"off",nil,"db.core","Controls whether or not SQL*Plus displays the elapsed time for each SQL statement.",'on,off')
    cfg.init("ConvertRAW2Hex","on",nil,"db.core","Convert raw data to Hex(text) format","on,off")
    cfg.init("CSVSEP",",",set_param,"db.core","Define the default separator between CSV fields.")
    cfg.init("PROMPTEXP","on",set_param,"db.core","Controls whether to prompt input when export SQL data",'on,off')
    cfg.init("READONLY",'off',set_param,"db.core","When set to on, makes the database connection read-only.",'on,off')
    cfg.init("starttime","",self.set_time,"db.core","Specify the default start time(in 'YYMMDD[HH24[MI[SS]]]') of some queries",nil,self)
    cfg.init("endtime","",self.set_time,"db.core","Specify the default end time(in 'YYMMDD[HH24[MI[SS]]]') of some queries",nil,self)
    env.event.snoop('ON_COMMAND_ABORT',self.abort_statement,self)
    env.event.snoop('TRIGGER_LOGIN',self.login,self)
    env.set_command(self,"ping","ping network latency of current connection. Usage: @@NAME [<count> <interval>] [<query>|<spid>]",self.ping,false,4)
    env.set_command(self,{"reconnect","reconn"}, "Re-connect to database with the last login account.",self.reconnnect,false,2)
    env.set_command(self,{"disconnect","disc"},"Disconnect current login.",self.disconnect,false,2)
    env.set_command(self,"sql2file",'Export Query Result into SQL file. Usage: @@NAME <file_name>[.sql|gz|zip] ["-r<remap_columns>"] ["-e<exclude_columns>"] <sql|cursor>'..txt ,self.sql2sql,'__SMART_PARSE__',3)
    env.set_command(self,"sql2csv",'Export Query Result into CSV file. Usage: @@NAME <file_name>[.csv|gz|zip] ["-r<remap_columns>"] ["-e<exclude_columns>"] <sql|cursor>'..txt ,self.sql2csv,'__SMART_PARSE__',3)
    env.set_command(self,"csv2sql",'Convert CSV file into SQL file. Usage: @@NAME <sql_file>[.sql|gz|zip] ["-r<remap_columns>"] ["-e<exclude_columns>"] <csv_file>'..txt ,self.csv2sql,false,3)
    local grid_desc=[[
        Print merge grid based on inputed queries: Usage: @@NAME {"<SQL1>",<sep>,["<SQL2>"| {...} ]}
        The input parameter must start with '{' and end with '}', as a LUA or JSON table format, support nested LUA/JSON tables
        
        Allows customizing the grid style by defining 'grid={attr1=<value1>[,...]}' of each SQL, including:
            topic="<title>"    :  block title
            footprint="<text>" :  block footprint
            width=<cols>       :  fixed width, if the output wider than the size, then the overflow part will be chopped. When -1 then align to its siblings
            height=<rows>      :  fixed height including titles, if the output longer than the size, then the overflow part will be chopped. When -1 then align to its siblings
            max_rows=<rows>    :  max print records
            pivot=<rows>       :  controls whether to pivot the records
            pivotsort=on/head  :  controls pivot style
            autohide=on/col/all:  controls whether to display the block in case of no record
            autosize='trim'    :  controls whether to eliminate the column whose values are all null, refer to option 'SET COLAUTOSIZE'

        Elements:
            sep     : Can be 3 values:
                        '+': merge query1 and query2 as single grid
                        '-': query1 above query2
                        '|': query1 left of query2
            sql text: Must be a string which enclosed by '',"", or [[ ]']
                      The comment inside the SQL supports defining the grid style, format:
                          grid={height=<rows>,width=<columns>,topic='<grid topic>',max_rows=<records>}

        Examples:
            Simple case:
            ============
            grid {
                'select name,value from v$sysstat where rownum<=5',
            '-','select class,count from v$waitstat where rownum<=10',
            '+','select event,total_Waits from v$system_event where rownum<20',
            '|','select stat_id,value from v$sys_time_model where rownum<20',
            }
        
            Lua style:
            ==========
            grid {[[select rownum "#",event,total_Waits from v$system_event where rownum<56]'], --Query#1 left to next merged grid(query#2/query#3/query#4)
                '|',{'select * from v$sysstat where rownum<=20',                                --Query#2 left to next merged grid(query#3/query#4))
                    '-', {'select rownum "#",name,hash from v$latch where rownum<=30',          --Query#3 above to query#4
                            '+',"select /*grid={topic='Wait State'}*/ * from v$waitstat"
                            }
                    },
                '-','select /*grid={topic="Metrix"}*/ * from v$sysmetric where rownum<=10'      --Query#5 under merged grid(query#1-#4)
                }

            JSON style:
            ===========
            grid [ 'select rownum "#",event,total_Waits from v$system_event where rownum<56', 
                '|',['select * from v$sysstat where rownum<=20',                            
                        '-', ['select rownum "#",name,hash from v$latch where rownum<=30',     
                            '+',"select /*grid={'topic':'Wait State'}*/ * from v$waitstat"]
                    ],
                    '-','select /*grid={"topic":"Metrix"}*/ * from v$sysmetric where rownum<=10']
        
            Cursor style:
            =============
            set verify off 
            var c1 refcursor
            var c2 refcursor
            begin
                open :c1 for select name,value from v$sysstat where rownum<=5;
                open :c2 for select class,count from v$waitstat where rownum<=15;
            end;
            /
            grid {
                    'c1 grid={topic="I am a cursor"}',
                '-','c2',
                '|',"select * from v$sysstat where rownum<=20 /*grid={topic='I am a SQL Text'}*/ "
            }

        Refer to 'system.snap' for more example
    ]]
    grid_desc=grid_desc:gsub("%]'%]",']]')

    env.set_command{obj=self,cmd="grid", 
                    help_func=grid_desc,
                    call_func=self.grid_print,
                    is_multiline=function(cmd,other_parts,stmt)
                        --`other_parts` is the new line, `stmt` the accumulated lines.
                        --Rebuild the text here (grid configs are small) and keep the
                        --original contract: the stored value is the part after the
                        --previously accumulated prefix.
                        local prev=""
                        if stmt then prev=table.concat(stmt,'\n')..'\n' end
                        local rest=prev..other_parts
                        if not rest:find('^%s*{') and not rest:find('^%s*%[') then return true,rest:sub(#prev+1) end
                        local part=rest:match('^%s*(%b{})') or rest:match('^%s*(%b[])')
                        if part then
                            return true,part:sub(#prev+1)
                        else
                            return false,rest:sub(#prev+1)
                        end
                    end,
                    parameters=2,
                    is_dbcmd=true}
end

function db_core:__onunload()
    self:disconnect()
end

function db_core:ping(...)
    local args={...}
    local stmt,count,interval
    for i=#args,1,-1 do
        if args[i] and not tonumber(args[i]) then
            stmt=table.remove(args,i):trim()
            break
        end
    end

    count,interval=args[1],args[2]
    count=tonumber(count) or 30
    interval=tonumber(interval) or 0.1

    if tonumber(args[3]) then
        local cmd=[[bash -c 'CIP=$(ss -Htnp 2>/dev/null \
            | awk '\''/pid=@3[,)]/{print $5}'\'' \
            | sed '\''s/:[0-9]*$//'\'' \
            | tr -d '\''[]'\'' \
            | grep -vE '\''^(0\.0\.0\.0|::)$'\'' \
            | sort -u \
            | head -1); \
            if [ -n "$CIP" ]; then ping -c @1 -w @2 "$CIP"; else echo "Cannot find IP for pid @3"; fi']]
        cmd=cmd:gsub('@3',args[3])
        cmd=cmd:gsub('@1',count)
        cmd=cmd:gsub('@2',interval)
        --print(cmd)
        env.os.execute(cmd)
        return
    end

    stmt=type(stmt)=='string' and stmt or (env.set.get("PLATFORM")=='oracle' and 'begin null;end;' or "select 'OK'")
    
    self:assert_connect()
    local done,res,cache
    env.set.set("feed","off")
    local total,v1,v2=0
    local cmd={db=self,sql=stmt,count=count,interval=interval}
    if event then event("ON_PING_BEGIN",cmd) end
    for i=1,count do
        if interval>0 then env.sleep(interval) end
        done,res,cache=pcall(self.exec_cache,self,stmt,{},"PingTest")
        local clock=self.dbMicrosecs
        total=total+clock
        local msg=("Round #%-4d  |  Latency(ms): %-6.3f  |  Result: "):format(i,clock*0.001)
        if done and type(res)=='userdata' then
            local rows=self.resultset:rows(res,30)
            if #rows==1 then
                print(msg..'Success')
            elseif #rows==2 and #rows[2]==1 then
                if i==1 then
                    v1=tonumber(rows[2][1])
                elseif i==count then
                    v2=tonumber(rows[2][1])
                end
                print(msg..rows[2][1])
            else
                print(msg)
                env.grid.print(rows)
                print(('-'):rep(120))
            end
            res:close()
        else
            print(msg..(done and 'Success' or 'Error'))
        end
    end
    self:close_cache("PingTest")
    cmd.latency=0.001/count*total
    local msg=("\nAvg Latency including SQL time(ms): %-6.3f"):format(cmd.latency)
    if v1 and v2 then
        msg=msg..("  |  Start: %.2f  |  End: %.2f  |  Delta per Round: %.3f"):format(v1,v2,1.0*(v2-v1)/count)
    end
    cmd.msg=msg
    if event then event("ON_PING_END",cmd) end
    if msg==cmd.msg then
        cmd.msg=msg..('  |  Est SQL Exec Time(ms): %.2f  |  Est Network Roundtrip Time(ms): %.3f'):format(0.05,cmd.latency-0.05)
    end
    print(cmd.msg)
end

function db_core:compute_delta(rs2,rs1,groups,aggrs)
    groups=groups:split('%s*,+%s*')
    aggrs=aggrs:split('%s*,+%s*')
    if type(rs2)=="userdata" then
        rs2=self.resultset:rows(rs2,-1)
    end
    if type(rs1)=="userdata" then
        rs1=self.resultset:rows(rs1,-1)
    end

    if type(rs1)~="table" or type(rs2)~="table" then return {} end
    local distincts={}
    for k,v in ipairs(rs2) do
        local keys={}
        for k1,v1 in ipairs(groups) do
            keys[k1]=v[tonumber(v1)]
        end
        distincts[table.concat(keys,',')]=k
    end
    
    for k,v in ipairs(rs1) do
        local keys={}
        for k1,v1 in ipairs(groups) do
            keys[k1]=v[tonumber(v1)]
        end
        keys=table.concat(keys,',')
        local row=rs2[distincts[keys]]
        if row then
            for k1,v1 in ipairs(aggrs) do
                v1=tonumber(v1)
                if tonumber(row[v1]) and tonumber(v[v1]) then
                    row[v1]=tonumber(row[v1])-tonumber(v[v1])
                end
            end
        end
    end
    return rs2
end

return db_core
