--init a global function to store CLI variables
local _G = _ENV or _G

local reader,coroutine,os,string,table,math,io,select,xpcall,pcall=reader,coroutine,os,string,table,math,io,select,xpcall,pcall

local getinfo, error, rawset, rawget = debug.getinfo, error, rawset, rawget

local pairs,ipairs=pairs,ipairs
local clear,concat=table.clear,table.concat
--[[
local global_vars,global_source,env={},{},{}
_G['env']=env
local global_meta=getmetatable(_G) or {}
function global_meta.__newindex(self,key,value) rawset(global_vars,key,value) end
function global_meta.__index(self,key) return rawget(global_vars,key) or rawget(_G,key) end
function global_meta.__newindex(self,key,value) rawset(global_vars,key,value) end
function global_meta.__pairs(self) return pairs(global_vars) end
global_meta.__call=global_meta.__newindex

debug.setmetatable(env,global_meta)
setmetatable(_G,global_meta)
--]]

local cache_path,is_fixed=nil,false
local function set_env(self, key, value, fixed) 
    if key=='_CACHE_PATH' then
        --if not fixed and is_fixed then return end
        local prev=cache_path
        value=value:gsub("%$",'_')
        cache_path,is_fixed=value,fixed
        if value and self.uv and self.uv.chdir then
            local done=pcall(self.uv.chdir,value)
            if done and prev~=cache_path then
                print('Working directory changed to '..cache_path)
            end
        end
    else
        rawset(self,key,value)
    end 
end

local env=setmetatable({},{
    __call =set_env,
    __index=function(self,key) 
        return key=='_CACHE_PATH' and cache_path or _G[key] 
    end,
    __newindex=set_env
})
local debug_mode=os.getenv("DEBUG_MODE")
local mt={}
for k,v in pairs{
    __declared = {},
    __index    = function(t,key) 
        local v= rawget(env,key)
        --if v==nil and t~=env then print(key,debug.traceback()) end
        return v 
    end,
    __newindex = function (t, n, v)
        if not mt.__declared[n] and env.WORK_DIR then
            if debug_mode and env.IS_ENV_LOADED and n~='reset_input' and n:upper()~=n then print('Detected unexpected global var "'..n..'" with', debug.traceback()) end
            rawset(mt.__declared, n,env.callee(5))
            --print(n,debug.traceback())
        end
        rawset(env, n, v)
    end
} do mt[k]=v end

rawset(_G,'env',env)
rawset(env,'globals',mt.__declared)
setmetatable(_G,mt)



local function abort_thread()
    if coroutine.running () then
        debug.sethook()
        --print(env.CURRENT_THREAD)
        --print(debug.traceback())
    end
end

_G['TRIGGER_EVENT']=function(key_event,key_name)
    local event={'keydown','keycode','uchar','isfunc','repeat','isalt','isctrl','isshift'}
    if type(key_event)=='table' or type(key_event)=='userdata' then
        for i,j in ipairs(event) do
            local v=key_event[i]
            if v~=nil then event[j],event[i]=v,v end
        end
    end
    event.name=tostring(key_name)
    env.safe_call(env.event and env.event.callback,5,"ON_KEY_EVENT",event,key_event)
    return event.isbreak and 2 or 0
end

local function pcall_error(e)
    return tostring(e) .. '\n' .. debug.traceback()
end

function env.ppcall(f, ...)
    return xpcall(f, pcall_error, ...)
end

local writer,_THREADS=writer,{_clock={}}
local dbcli_stack,dbcli_cmd_history={},{}
local dbcli_current_item=dbcli_stack
env.__DBCLI__STACK,env.__DBCLI__CMD_HIS=dbcli_stack,dbcli_cmd_history
env.RUNNING_THREADS=_THREADS

function env.is_main_thread()
    return #_THREADS<=2
end

local function push_stack(cmd)
    local threads=_THREADS
    local thread,isMain,index=env.register_thread()
    local item,callee={},env.callee(4)
    local parent=dbcli_stack[index-1]
    if parent then
        for k,v in pairs(parent) do
            if type(k) ~="number" then item[k]=v end
        end
    end

    dbcli_stack[index],dbcli_current_item,dbcli_stack.last=item,item,index

    item.clock,item.command,item.callee,item.parent,item.level,item.id=_THREADS._clock[index],cmd,callee,parent,index,thread

    item=dbcli_stack[index+1]
end

local function push_history(cmd)
    cmd=cmd:gsub("%s+"," "):gsub("^%+",""):sub(1,200)
    dbcli_cmd_history[#dbcli_cmd_history+1]=("%d: %s%s"):format(dbcli_current_item.level, string.rep("   ",dbcli_current_item.level-1),cmd)
    while #dbcli_cmd_history>1000 do
        table.remove(dbcli_cmd_history,1)
    end
end

function env.print_stack()
    local stack=concat({"CURRENT_ID:",tostring(dbcli_current_item.id),"   CURRENT_LEVEL:",dbcli_current_item.level,"   CURRENT_COMMAND:",dbcli_current_item.command}," ")
    stack=stack..'\n'..table.dump(dbcli_stack)
    stack=stack..'\n'.."Historical Commands:\n===================="
    stack=stack..'\n'..concat(dbcli_cmd_history,'\n')
    print(stack)
end

--Build command list
env._CMDS=setmetatable({___ABBR___={}},{
    __index=function(self,key)
        if not key then return nil end
        key=key:upper()
        local abbr=rawget(self,'___ABBR___')
        local value=rawget(self,key) or rawget(abbr,key)
        return value and rawget(abbr,value) or value
    end,

    __newindex=function(self,key,value)
        local abbr=rawget(self,'___ABBR___')
        if not key then return end
        if rawget(abbr,key) then
            if type(value)=="table" then
                rawset(abbr,key,value)
            else
                local cmd=rawget(abbr,key)
                rawset(abbr,key,value)
                if type(cmd)=="string" then
                    for k,v in pairs(abbr) do
                        if v==cmd then rawset(abbr,k,value) end
                    end
                end
            end
        else
            rawset(self,key,value)
        end
    end,

    __pairs=function(self)
        local p,abbr={},rawget(self,'___ABBR___')
        for k,v in pairs(abbr) do
            if not abbr[v] then p[k]=v end
        end
        return pairs(p)
    end
})

--
env.space="    "
local _CMDS=env._CMDS

local previous_prompt
function env.set_subsystem(cmd,prompt)
    if cmd~=nil then
        env._SUBSYSTEM=cmd
        console.isSubSystem=true
        env.set_prompt(cmd,prompt or cmd,nil,6)
    else
        env._SUBSYSTEM,_G._SUBSYSTEM=nil,nil
        console.isSubSystem=false
        env.set_prompt(nil,nil,nil,6)
    end
end

local terminator_patt,terminator='%f[<%w]<<(%S+)[ \r]*$'
function env.check_cmd_end(cmd,other_parts,stmt)
    if not _CMDS[cmd] then
        return true,other_parts
    end
    local prev=""

    if type(stmt)=='table' then
        for i=#stmt,1,-1 do
            if stmt[i]:trim()~='' then
                prev=stmt[i]..'\n'
                break
            end
        end
    end

    --print(other_parts,debug.traceback())
    if terminator then 
        if other_parts and (prev..other_parts):trim():sub(-#terminator)==terminator then
            return true,other_parts
        end
        return false,other_parts
    elseif not _CMDS[cmd].MULTI then
        return true,other_parts and env.COMMAND_SEPS.match(other_parts)
    elseif type(_CMDS[cmd].MULTI)=="function" then

        return _CMDS[cmd].MULTI(cmd,other_parts,stmt)
    elseif _CMDS[cmd].MULTI=='__SMART_PARSE__' then
        return env.smart_check_end(cmd,other_parts,_CMDS[cmd].ARGS,stmt)
    end

    local match,typ,index = env.COMMAND_SEPS.match(prev..other_parts)
    if index==0 then
        return false,other_parts
    end
    return true,match:sub(#prev+1)
end

function env.smart_check_end(cmd,rest,from_pos,stmt)
    local other_parts=rest
    if stmt and #stmt > 0 then
        other_parts=concat(stmt,'\n')..' '..other_parts
    end
    local args=env.parse_args(from_pos,other_parts,stmt)
    if #args==0 then
        return true,env.COMMAND_SEPS.match(rest) 
    end
    for k=#args,1,-1 do
        if not env.check_cmd_end(args[k]:upper(),concat(args,' ',k+1)) then
            return false,rest
        end
    end
    return true,env.COMMAND_SEPS.match(rest)
end

env.root_cmds={}
local function _new_command(obj,cmd,help_func,call_func,is_multiline,parameters,is_dbcmd,allow_overriden,is_pipable,color,is_blocknewline)
    local abbr={}
    if not cmd then return end
    if not parameters then
        env.raise("Incompleted command["..cmd.."], number of parameters is not defined!")
    end

    local cmds=type(cmd)~="table" and {cmd} or cmd
    
    for i=1,#cmds do
        cmds[i]=cmds[i]:upper()
        if _CMDS[cmds[i]] then
            if _CMDS[cmds[i]].ISOVERRIDE~=true then
                env.raise("Command '"..cmds[i].."' is already defined in ".._CMDS[cmds[i]]["FILE"])
            else
                _CMDS[cmds[i]]=nil
            end
        end
        if i>1 then table.insert(abbr,cmds[i]) end
    end

    cmd=cmds[1]
    
    local src=env.callee()
    local desc=help_func
    local args= obj and {obj,cmd} or {cmd}
    if type(help_func) == "function" then
        desc=help_func(table.unpack(args))
    elseif type(help_func) =="table" then
        desc,help_func=help_func[1],help_func[2]
        if not help_func then help_func=desc end
        if type(desc)=="function" then
            desc=desc(table.unpack(args))
        end
    end

    for i=1,#cmds do 
        _CMDS.___ABBR___[cmds[i]]=cmd
        env.root_cmds[cmds[i]]=desc
    end

    if type(desc)=="string" then
        desc = desc:gsub("^%s*[\n\r]+",""):match("([^\n\r]+)")
    elseif desc then
        env.warn(cmd..': Unexpected command definition, the description should be a function or string, but got '..type(desc))
        desc=nil
    end

    _CMDS[cmd]={
        OBJ       = obj,          --object, if the connected function is not a static function, then this field is used.
        FILE      = src,          --the file name that defines & executes the command
        DESC      = desc,         --command short help without \n
        HELPER    = help_func,    --command detail help, it is a function
        FUNC      = call_func,    --command function
        MULTI     = is_multiline or false,
        ABBR      = concat(abbr,','),
        ARGS      = parameters,
        DBCMD     = is_dbcmd,
        COLOR     = color,
        ISOVERRIDE= allow_overriden,
        ISPIPABLE = is_pipable,
        ISBLOCKNEWLINE=is_blocknewline==true
    }
end

function env.set_command(...)
    local tab,siz=select(1,...),select('#',...)
    if siz==1 and type(tab)=="table" and (tab.cmd or tab[2]) then
        return _new_command(tab.obj or tab[1],tab.cmd or tab[2],tab.help_func or tab[3],tab.call_func or tab[4],tab.is_multiline or tab[5],tab.parameters or tab[6],tab.is_dbcmd or tab[7],tab.allow_overriden or tab[8],tab.is_pipable or tab[9],tab.color or tab[10],tab.is_blocknewline or tab[11])
    else
        return _new_command(...)
    end
end

function env.rename_command(name,new_name)
    local info=_CMDS[name]
    if not info then return end
    local old_name={}
    for k,v in pairs(_CMDS.___ABBR___) do
        if _CMDS[k]==info then
            old_name[#old_name+1],_CMDS[k]=k
        end
    end

    if type(new_name)=="string" then
        info.ABBR=""
        new_name={new_name}
    else
        info.ABBR=concat(new_name,",",2):upper()
    end
    
    for k,v in ipairs(new_name) do
        new_name[k]=v:upper()
        _CMDS.___ABBR___[v:upper()]=new_name[1]:upper()
    end
    _CMDS[new_name[1]:upper()]=info
    console:renameCommand(old_name,new_name)
end

function env.get_command_by_source(list)
    local cmdlist={}
    if type(list)=="string" then list={list} end
    for k,v in pairs(_CMDS.___ABBR___) do
        while type(v)=="string" do v=_CMDS.___ABBR___[v] end
        for _,name in ipairs(list) do
            name=name=="default" and env.callee():match("([^\\/]+)#") or name
            if v.FILE:lower():match('[\\/]'..name:lower()..'#') then
                local sub=1
                --Bug I fix: env.alias may not be loaded yet (e.g. called during early
                --bootstrap or from a minimal env). Guard against nil to avoid crash.
                if name=='alias' and env.alias and env.alias.cmdlist then
                    sub = env.alias.cmdlist[k]
                    sub = sub and sub.desc or 1
                end
                cmdlist[k]=sub 
            end
        end
    end
    return cmdlist
end


function env.remove_command(cmd)
    cmd=cmd:upper()
    if not _CMDS[cmd] then return end
    env.root_cmds[cmd]=nil
    local src=env.callee()
    --if src:gsub("#%d+","")~=_CMDS[cmd].FILE:gsub("#%d+","") then
    --    env.raise("Cannot remove command '%s' from %s, it was defined in file %s!",cmd,src,_CMDS[cmd].FILE)
    --end

    _CMDS[cmd]=nil
    for k,v in pairs(_CMDS.___ABBR___) do
        if(v==cmd) then _CMDS.___ABBR___[k]=nil end
    end
end

function env.callee(idx)
    if not idx then idx=3 end
    local info
    if type(idx)=="number" then 
        info=getinfo(idx)
    else
        info={source=tostring(idx),currentline=0}
    end
    if not info then return nil end
    local src=info.source:gsub("^@+","",1)
    if src:lower():find(env.WORK_DIR:lower(),1,true) then
        src=src:sub(#env.WORK_DIR+1)
    end
    return src:gsub("%.%w+$","#"..info.currentline)
end

function env.format_error(src,errmsg,...)
    if not errmsg then return end
    errmsg=(tostring(errmsg) or "")
    local HIR,NOR,count="","",0
    if env.ansi and env.set and env.set.exists("ERRCOLOR") then
        HIR,NOR=env.ansi.get_color(env.set.get("ERRCOLOR")),env.ansi.get_color('NOR')
        errmsg=errmsg:strip_ansi()
    end

    env.log_debug("ERROR",errmsg)
    env.log_debug('ERROR',debug.traceback)
    if errmsg:find('Exception%:') or errmsg:find(':%d+: (%u%u+%-%d%d%d+)') or errmsg:find('Error Msg =') or errmsg:find('Error Message =') then
        errmsg,count=errmsg:gsub('^.-(%u%u+%-%d%d%d+)','%1') 
        if count==0 then
            errmsg=errmsg:gsub('^.*%s([^%: ]+Exception%:%s*)','%1'):gsub(".*[IS][OQL]+%w*Exception:%s*","")
        end
    elseif errmsg:find('^(%u%u+%-%d%d%d+)') then
        count = 1
    end
    errmsg=errmsg:gsub("\n%s+at%s+.*$","")
    errmsg=errmsg:gsub("^.*000%-00000%:%s*",""):rtrim()
    if src and (count or 0)==0 then
        local name,line=src:match("([^\\/]+)%#(%d+)$")
        if name then
            name=name:upper():gsub("_",""):sub(1,3)
            errmsg=string.format("%s-%05i: %s",name,tonumber(line),errmsg)
        end
    end

    if select('#',...)>0 then
        errmsg=errmsg:format(...) 
    end

    return errmsg=="" and errmsg or (HIR..errmsg:gsub(' *\n',NOR..'\n'..HIR)..NOR)
end

function env.warn(...)
    local str,count=env.format_error(nil,...)
    if str and str~='' then print(str,'__BYPASS_ERROR__') end
end

function env.raise_error(...)
    local str=env.format_error(nil,...)
    if not str then print(debug.traceback()) end
    return error(str or '')
end

function env.raise(index,...)
    local stack
    if type(index)~="number" then
        index,stack=3,{index,...}
    else
        stack={...}
    end
    
    table.insert(stack,1,(env.callee(index)))
    local str=env.format_error(table.unpack(stack))
    return error(str)
end

function env.checkerr(result,index,msg,...)
    local stack
    if result then return end
    if type(index)~="number" then
        stack={4,index,msg,...}
    else
        stack={index+3,msg,...}  
    end
    if type(stack[2])=="function" then stack[2]=stack[2](table.unpack(stack,3)) end
    env.raise(table.unpack(stack))
end

function env.checkhelp(arg)
    env.checkerr(arg,env.help.help,env.CURRENT_CMD)
end

local co_stacks={}
local co_busy=setmetatable({}, {__mode='k'})

local function _exec_command(name,params)
    local result
    local cmd=_CMDS[name:upper()]
    if not cmd then
        return env.warn("No such command '%s'!",name)
    end
    if not cmd.FUNC then return end
    if env.printer then
        env.printer.write(env.ansi.get_color("NOR"))
    end
    local funs=type(cmd.FUNC)=="table" and cmd.FUNC or {cmd.FUNC}
    local args= cmd.OBJ and {1,cmd.OBJ,table.unpack(params)} or {1,table.unpack(params)}
    for _,func in ipairs(funs) do
        local co,_,index=env.register_thread()
        co=co_stacks[index+1]
        if not co or coroutine.status(co)~='suspended' or co_busy[co] then
            co=coroutine.create(
                function(f)
                    while f do
                        co_busy[co]=true
                        local r=f[1](table.unpack(f,2))
                        co_busy[co]=false
                        f=coroutine.yield(r)
                    end
                end)
            co_busy[co]=false
        end
        env.register_thread(co)
        args[1]=func
        local res={coroutine.resume(co,args)}
        env.register_thread()
        --local res = {pcall(func,table.unpack(args))}
        if not res[1] then
            result=res
            env.log_debug("CMD",res[2])
            env.warn(res[2])
        elseif not result then
            result=res
        end
    end

    if not result or not result[1] then error('000-00000:') end
    
    return table.unpack(result)
end


function env.register_thread(this,isMain)
    local threads=_THREADS
    local current,isRoot=coroutine.running()
    if this==current then 
        isMain=isRoot
    elseif not this then 
        this,isMain=current,isRoot
    else
        isMain = false
    end
    if isMain then threads[this],threads[1]=1,this end

    local index,clock=threads[this],threads._clock
    if not index then
        index=(isRoot and 1 or threads[current])+1
        threads[this],threads[index],clock[index]=index,this,os.timer()
    else
        for i=index+1,#threads do 
            threads[i],threads[threads[i]]=nil,nil
        end
        if not clock[index] then clock[index]=os.timer() end
    end
    co_stacks[index]=this
    return this,isMain,index
end

function env.reset_threads()
end

function env.exec_command(cmd,params,is_internal,arg_text)
    local name=cmd:upper()
    local event=env.event and env.event.callback
    local this,isMain,index=env.register_thread()
    is_internal,arg_text=is_internal or false,arg_text or ""
    env.CURRENT_CMD=name
    
    if isMain then
        if writer then env.ROOT_CMD=name end
        --collectgarbage("stop")
        env.log_debug("CMD",name,params)
        console.timer:start()
    else
        if not env.isInterrupted then env.isInterrupted=console.cancelSeq>0 end
        env.checkerr(env.isInterrupted~=true,"Operation is cancelled.")
    end
    
    if event and not is_internal then
        name,params,is_internal,arg_text=table.unpack((event("BEFORE_COMMAND",{name,params,is_internal,arg_text})))
    end
    local clock=os.timer()
    local res={pcall(_exec_command,name,params,arg_text)}
    if not env then return end
    clock=math.floor((os.timer()-clock)*1e3)/1e3
    if event and not is_internal then 
        event("AFTER_COMMAND",name,params,res[2],is_internal,arg_text,clock,res[1])
    end
    if not isMain and not res[1] and (not env.set or env.set.get("OnErrExit")=="on") then error() end

    if isMain then
        collectgarbage("collect")
        env.set_prompt(nil,env.PRI_PROMPT)
        console.timer:stop()
    end
    return table.unpack(res,2)
end

local is_in_multi_state=false
local curr_stmt,curr_cmd,multi_cmd

local cache_prompt,fix_prompt

local prompt_stack={_base="SQL",default=0}
--env.prompt_stack=prompt_stack
function env.set_prompt(class,default,is_default,level)
    if default then
        if env.ansi then default=env.ansi.convert_ansi(default) end
        if not env._SUBSYSTEM  then 
            default=(default==default:lower() or default==default:upper()) and default:upper() or default
        end
    end

    local new='manual'
    if class==nil then
        class='default'
    elseif class==new then
        prompt_stack[new]=prompt_stack[new] or (prompt_stack['default']+1)
        level=prompt_stack[new]
    elseif class~=new and prompt_stack[new] and level then
        prompt_stack[new],prompt_stack[prompt_stack[new]]=nil
    end

    level=level or prompt_stack[class] or 0
    if default==nil or is_default then
        default=nil
        prompt_stack[level]=level==0 and prompt_stack._base or nil
        prompt_stack[new]=nil
    else
        if class~='default' then
            prompt_stack[class]=level
        end
        prompt_stack[level]=default
    end

    for i=9,0,-1 do
        if prompt_stack[i] then
            default,prompt_stack['default']=prompt_stack[i],i
            break
        end
    end

    if env._SUBSYSTEM or (default and not default:match("[%w]%s*$")) then 
        env.PRI_PROMPT=default
    else
        env.PRI_PROMPT=(default or "").."> "
    end

    --Floor the continuation/echo indent to env.space: an empty or invisible main
    --prompt (PRI_PROMPT=="") would otherwise make MTL_PROMPT=="", so multi-line
    --continuation lines and printer.lua's command echo lose their indentation, and
    --CURRENT_PROMPT==MTL_PROMPT would wrongly read as "still in a multi-line command".
    env.CURRENT_PROMPT,env.MTL_PROMPT=env.PRI_PROMPT,(" "):rep(math.max(#env.PRI_PROMPT,#env.space))
    if env.CURRENT_PROMPT=='TIMING> ' then
        local current,isRoot=coroutine.running()
        if isRoot then
            local clock=math.floor((os.timer()-_THREADS._clock[1])*1e3)/1e3
            env.CURRENT_PROMPT=string.format('%06.2f',clock)..'> '
            env.MTL_PROMPT=(" "):rep(#env.CURRENT_PROMPT)
            _THREADS._clock[1]=os.timer()
        end 
    end
    return default
end

function env.pending_command()
    return curr_stmt and #curr_stmt>0
end


function env.parse_args(cmd,rest,is_cross_line)
    --deal with the single-line commands
    local arg_count,terminator,terminator_str
    if type(cmd)=="number" then
        arg_count=cmd+1
    else
        if not cmd then
            cmd,rest=env.COMMAND_SEPS.match(rest):match('(%S+)%s*(.*)')
            cmd = cmd and cmd:upper() or "_unknown_"
            print(debug.traceback())
        end

        env.checkerr(_CMDS[cmd],'Unknown command "'..cmd..'"!')
        arg_count=_CMDS[cmd].ARGS
    end

    if rest then rest=rest:rtrim() end
    if rest=="" then 
        rest = nil 
    elseif rest then
        terminator=rest:match('([^\r\n]*)'):match(terminator_patt)
        if terminator then 
            terminator_str='<<'..terminator
            rest=rest:trim()
            if rest:sub(-#terminator-1)=='\n'..terminator then
                rest=rest:sub(1,-#terminator-2)
            end
            if rest:sub(1,#terminator_str)==terminator_str then
                rest=rest:sub(#terminator_str+1):trim()
                arg_count=math.min(2,arg_count)
            end

        end
    end
    
    local args={}
    if arg_count == 1 then
        args[#args+1]=(curr_cmd and cmd==curr_cmd:upper() and curr_cmd or cmd)..(rest and #rest> 0 and (" "..rest) or "")
        curr_cmd=nil
    elseif arg_count == 2 then
        if type(rest)=="string" and not rest:match('".+" *%. *".+"') then
            local rest1=rest:gsub('^"(.*)"$','%1')
            if not rest1:find('[^\\]"') then rest=rest1 end
        end
        args[#args+1]=rest
    elseif rest then
        local piece=""
        local quote='"'
        local is_quote_string=false
        local count=0
        local n=#rest
        local i=1
        --Batch-extract each argument with find+sub instead of appending one char
        --at a time: the old `piece=piece..char` re-copied the whole argument on
        --every character, so a single long quoted/plain argument (e.g. a big
        --`set v "<huge text>"`) was O(n^2). Scanning to the next decision char
        --keeps it O(n); terminator/scope/count-break behavior is unchanged.
        local just_ended,end_char,end_i=false
        while i<=n do
            local char=rest:sub(i,i)
            just_ended=false
            --(A) heredoc terminator, checked in both states before accumulation
            if char=='<' and terminator and rest:sub(i,i+#terminator_str-1)==terminator_str then
                rest=rest:sub(i+#terminator_str):trim()
                if piece~="" then args[#args+1]=piece end
                args[#args+1]=rest
                piece=""
                break
            end
            if is_quote_string then
                --(B) inside quotes: batch to the next '"' (or '<' when heredoc is set)
                local stop
                if terminator then stop=rest:find('[<"]',i) else stop=rest:find('"',i,true) end
                if stop and stop>i then
                    piece=piece..rest:sub(i,stop-1); i=stop; char=rest:sub(i,i)
                elseif not stop then
                    piece=piece..rest:sub(i); i=n+1
                end
                if i<=n then
                    if char=='<' and terminator and rest:sub(i,i+#terminator_str-1)==terminator_str then
                        rest=rest:sub(i+#terminator_str):trim()
                        if piece~="" then args[#args+1]=piece end
                        args[#args+1]=rest
                        piece=""
                        break
                    elseif char==quote then
                        piece=piece..quote
                        if (rest:sub(i+1,i+1):match("%s") or n==i) and not piece:match('".+" *%. *".+"') then
                            local piece1=piece:gsub('^"(.*)"$','%1')
                            args[#args+1]=piece1:find('[^\\]"') and piece or piece1
                            piece,is_quote_string='',false
                            just_ended,end_char,end_i=true,quote,i
                        end
                        i=i+1
                    else
                        piece=piece..char; i=i+1   --'<' that is not the terminator: ordinary char
                    end
                end
            else
                if char==quote then
                    is_quote_string,piece=true,piece..quote; i=i+1        --(C) open quote
                elseif piece=='' and (char=='[' or char=='{') then          --(D) balanced scope
                    local scope=(rest:sub(i)..' '):match('^%b'..char..(char=='[' and ']' or '}')..'%s')
                    if scope then
                        args[#args+1]=scope
                        if scope:sub(1,2)=='[[' and scope:sub(-3,-2)==']]' then
                            args[#args]=scope:sub(3,-4)..scope:sub(-1)
                        end
                        end_i=i; i=i+#scope
                        just_ended,end_char=true,char
                    else
                        piece=char; i=i+1
                    end
                elseif not char:match("%s") then                            --(E) plain token: batch
                    local stop
                    if terminator then stop=rest:find('[%s"<]',i) else stop=rest:find('[%s"]',i) end
                    if stop and stop>i then
                        piece=piece..rest:sub(i,stop-1); i=stop
                    elseif not stop then
                        piece=piece..rest:sub(i); i=n+1
                    else
                        piece=piece..char; i=i+1                            --stray '<': ordinary char
                    end
                elseif piece~='' then                                       --(F) whitespace ends token
                    args[#args+1]=piece; piece=''
                    just_ended,end_char,end_i=true,char,i
                    i=i+1
                else
                    i=i+1                                                   --(G) skip whitespace
                end
            end

            --(H) last-parameter check, unchanged from the old loop
            if just_ended then
                count=#args
                local name=args[count]:upper()
                local is_multi_cmd=end_char~=quote and is_cross_line==true and _CMDS[name] and _CMDS[name].MULTI
                if count>=arg_count-2 or is_multi_cmd then
                    piece=rest:sub(end_i+1):ltrim()
                    local piece1=piece:gsub('^"(.*)"$','%1')
                    if not piece1:find('[^\\]"') then piece=piece1 end
                    if terminator and piece:find(terminator_str,1,true)==1 then
                        piece=piece:sub(#terminator_str+1):ltrim()
                    end
                    if is_multi_cmd and _CMDS[name].ARGS==1 then
                        args[count],piece=args[count]..' '..piece,''
                    elseif piece~='' then
                        args[count+1],piece=piece,''
                    end
                    break
                end
            end
        end
        --If the quote is not in couple, then treat it as a normal string
        if piece:sub(1,1)==quote then
            for s in piece:gmatch('(%S+)') do
                args[#args+1]=s
            end
        elseif not piece:match("^%s*$") then
            args[#args+1]=piece
        end
    end
    return args,cmd
end

function env.force_end_input(exec,is_internal)
    if curr_stmt and multi_cmd then
        local text=concat(curr_stmt,'\n')
        local stmt={multi_cmd,env.parse_args(multi_cmd,text,true)}
        multi_cmd,curr_stmt=nil,nil
        env.set_prompt(nil,env.PRI_PROMPT)
        if exec~=false then
            env.exec_command(stmt[1],stmt[2],is_internal,text)
        else
            return stmt[1],stmt[2]
        end
    end
    multi_cmd,curr_stmt=nil,nil
    return
end

local function _eval_line(line,exec,is_internal,not_skip)
    if type(line)~='string' then
        print('unexpected line: ['..type(line)..']'..toString(line))
        return
    end
    if not line:find('%S') then
        if env._SUBSYSTEM and not dbcli_current_item.skip_subsystem and not line:find('%S') then
            line='\1'
        else
            if is_internal and multi_cmd then return env.force_end_input(exec,is_internal) end
            return 
        end
    end
    local subsystem_prefix=""
    --Remove BOM header
    if not env.pending_command() then
        push_stack(line)
        subsystem_prefix=env._SUBSYSTEM and (env._SUBSYSTEM.." ") or ""
        local cmd=env.parse_args(2,line)[1]
        curr_cmd=cmd
        if dbcli_current_item.skip_subsystem and not not_skip then
            subsystem_prefix=""
        elseif cmd:sub(1,1)=='.' and _CMDS[cmd:upper():sub(2)] then
            subsystem_prefix=""
            dbcli_current_item.skip_subsystem=true
            line=line:gsub("^[ %.]+","")
        elseif cmd:lower()==subsystem_prefix:lower() then
            subsystem_prefix=""
        end

        if subsystem_prefix~="" then
            if exec~=false then
                line=line:gsub('%z+$','')
                env.exec_command(env._SUBSYSTEM,{line})
                return;
            else
                return env._SUBSYSTEM,{line}
            end
        end

        line=line:gsub('^[%s%z`\239\187\191 \t]+','')
        if line:match('^([^%w])') then
            local cmd=""
            for i=math.min(#line,5),1,-1 do
                cmd=line:sub(1,i)
                if _CMDS[cmd] then
                    if #line>i and not line:sub(i+1,i+1):find('%s') then
                        line=cmd..' '..line:sub(i+1)
                    end
                    break
                end
            end
        end
    end

    local function check_multi_cmd(lineval)
        local done
        if not curr_stmt then curr_stmt={} end
        done,lineval=env.check_cmd_end(multi_cmd,lineval,curr_stmt)
        curr_stmt[#curr_stmt+1]=lineval
        if done or is_internal then
            return env.force_end_input(exec,is_internal)
        end
        return multi_cmd
    end
    
    local cmd,line_terminator,rest,pipe_cmd,param
    if line:find('|',1,true) then
        rest,pipe_cmd,param=(' '..line):match('^(.-[^|]+)|%s*(%w+)([^|]*)$')
    end
    if pipe_cmd and _CMDS[pipe_cmd:upper()] and _CMDS[pipe_cmd:upper()].ISPIPABLE==true then
        rest=rest:ltrim()
        --The statement terminator (';', '/', a newline) closes the whole piped statement, so peel it
        --off the param before the param test below and put it back at the end of the rebuilt line.
        --Without this, "select ... | more;" left param=";", the '^%W' test rejected the pipe and the
        --line fell through to the SQL path - Oracle then reported ORA-00933 at the '|'.
        if param~='' then param,line_terminator=env.COMMAND_SEPS.match(param) end
        if not rest:find('^!') and not rest:upper():find('^HOS') and (param:ltrim():find('^[/%+%.%-]') or not param:ltrim():find('^%W')) then 
            if param~='' then param='"'..env.COMMAND_SEPS.match(param:trim('"')):trim()..'"' end
            if param:gsub('%s+','')=='""' then param='' end
            if multi_cmd then
                param,multi_cmd=param..' '..multi_cmd..' '..concat(curr_stmt,'\n'),nil
            end
            pipe_cmd=pipe_cmd..' '..param..' '..rest
            if line_terminator then pipe_cmd=pipe_cmd:gsub('[ \t]+$','')..line_terminator end
            return env.eval_line(pipe_cmd,exec,true,not_skip)
        end
    end

    if multi_cmd then return check_multi_cmd(line) end
    line,line_terminator=env.COMMAND_SEPS.match(line)
    cmd,rest=line:match('^%s*(/?[^%s/]*)[%s]*(.*)')
    --if #cmd>2 and (cmd:find('^/%*') or cmd:find('^%-%-')) then cmd,rest=line:sub(1,2),line:sub(3) end
    if not rest or not cmd or cmd=="" then return end

    cmd=cmd:upper()
    env.CURRENT_CMD=cmd
    terminator=nil
    if not (_CMDS[cmd]) then
        local warning=("No such command '%s', please type 'help' for more information."):format(cmd)
        if exec==false then
            return nil,nil,warning
        end
        return env.warn(warning)
    elseif not line_terminator and not rest:find('\n',1,true) then 
        terminator=rest:match(terminator_patt)
        if terminator then
            terminator,multi_cmd,curr_stmt,env.CURRENT_PROMPT='\n'..terminator,cmd,{},env.MTL_PROMPT
            return check_multi_cmd(rest)
        end
    end
    
    if _CMDS[cmd].MULTI then --deal with the commands that cross-lines
        curr_stmt={}
        multi_cmd=cmd
        env.CURRENT_PROMPT=env.MTL_PROMPT
        return check_multi_cmd(rest..(line_terminator or ""))
    end

    --print('Command:',cmd,table.concat (args,','))
    local args=env.parse_args(cmd,rest)
    if exec~=false then
        env.exec_command(cmd,args,is_internal,rest)
    else
        return cmd,args
    end
end

local _cmd,_args,_errs,_line_stacks,full_text=nil,nil,nil,{}
local _line_size=0
function env.parse_line(line,exec)
    if(_line_size==0) then
        multi_cmd,curr_stmt=nil,nil
        env.set_prompt(nil,env.PRI_PROMPT)
    end
    local is_not_end,cnt=true,0
    for w in line:gsplit('\n',true) do
        cnt=cnt+1
        _line_size=_line_size+1
        _line_stacks[_line_size]=w
        if is_not_end then
            _cmd,_args,_errs=_eval_line(w,false)
            is_not_end=env.CURRENT_PROMPT==env.MTL_PROMPT
            if not is_not_end then
                full_text=concat(_line_stacks,'\n')
                clear(_line_stacks)
                _line_size=0
            end
        end
    end

    if exec and not is_not_end then return env.execute_line() end
    local is_block=env._CMDS[_cmd] and env._CMDS[_cmd].ISBLOCKNEWLINE or false
    return is_not_end,env.CURRENT_PROMPT,is_block,cnt
end

function env.execute_line()
    local cmd,args
    cmd,args,_cmd,_args=_cmd,_args
    if cmd then
        pcall(env.exec_command,cmd,args,false,full_text)
    elseif _errs then
        env.warn(_errs)
        _errs=nil
        _line_size=0
        clear(_line_stacks)
    end
    if _line_size>0 then
        full_text=concat(_line_stacks,'\n')
        clear(_line_stacks)
        _line_size=0
        env.parse_line(full_text,true)
    end
end


function env.modify_command(_,key_event)
    --print(key_event.name)
    if key_event.name=="CTRL+C" or key_event.name=="CTRL+D" then
        env.isInterrupted=true
        if env.IS_ASKING then return end
        multi_cmd,curr_stmt=nil,nil
        env.set_prompt(nil,env.PRI_PROMPT)
        clear(_line_stacks)
        _line_size=0
    elseif key_event.name=="CTRL+BACK_SPACE" or key_event.name=="SHIFT+BACK_SPACE" then --shift+backspace
        console:invokeMethod("backwardDeleteWord")
        key_event.isbreak=true
    elseif key_event.name=="CTRL+LEFT" or key_event.name=="SHIFT+LEFT" then --ctrl+arrow_left
        console:invokeMethod("previousWord")
        key_event.isbreak=true
    elseif key_event.name=="CTRL+RIGHT" or key_event.name=="SHIFT+RIGHT" then --ctrl+arrow_right
        console:invokeMethod("nextWord")
        key_event.isbreak=true
    end
end

local callbacks={}
function env.eval_line(lines,exec,is_internal,is_skip)
    if env.event then
        callbacks[1]=lines
        lines=env.event.callback('BEFORE_EVAL',callbacks)[1]
    end
    local stack=lines:split("[\n\r]+")
    for index,line in ipairs(stack) do
        if index==#stack then
            return _eval_line(line,exec,is_internal,is_skip)
        else
            _eval_line(line,exec,false,false)
        end
    end
end

function env.testcmd(command)
    env.checkerr(command,"Usage: -p <other command>")
    local cmd,args=env.eval_line(command,false,true)
    if not cmd then return end
    print("Command    : "..cmd.."\nParameters : "..#args..' - '..(_CMDS[cmd].ARGS-1).."\n============================")
    for k,v in ipairs(args) do
        print(string.format("%-2s = %s",k,v))
    end
end

function env.safe_call(func,...)
    if not func then return end
    local res,rtn=pcall(func,...)
    if not res then
        return env.warn(tostring(rtn):replace(env.WORK_DIR,""))
    end
    return rtn
end

env.VERTICALS,env.VERTICAL_PATTERN=nil,'%f[\\]\\G(%d*)%s*$'

function env.set_endmark(name,value)
    if not value then return end
    if value:gsub('[\\%%]%a',''):match('[%w]') then return print('The delimiter cannot be alphanumeric characters. ') end;
    local p={}
    local k=0
    for v in value:gmatch('[^ ,]+') do
        k=k+1
        p[k]=v:gsub('\\(%w)',function(s) return s=='n' and '\n' or s=='r' and '\r' or s=='t' and '\t' or '%f[\\]\\'..s end)
        local c=p[k]:gsub("(.?)([%$%(%)%^%.])",function(a,b) return a..(a=="%" and "" or "%")..b end)
        p[k]="^(.-)[ \t]*("..c..(#(c:gsub("%%",""))==1 and "+" or "")..")[ \t%z]*$"
    end

    env.COMMAND_SEPS=p
    local vertical_pattern=env.VERTICAL_PATTERN
    local zero,G='\0','\\G'
    env.COMMAND_SEPS.match=function(s)
        local s2=s:sub(-32)
        local idx,c,r,r1=0
        for i=1,1 do
            if i==2 and not idx then break end
            if s2:sub(-1)==zero then
                s2,r,idx=s2:sub(1,-2),zero,2
            end
            if r~=G then
                s2=s2:gsub(vertical_pattern,
                    function(c)
                        env.VERTICALS=tonumber(c) or env.set.get("printsize")
                        r,idx=G,2
                    return '' end)
            end
            for i,v in ipairs(p) do
                if r1 then break end
                c,r1=s2:match(v)
                if c then
                    s2,r,idx=c,r1,i
                end
            end
        end
        --When no terminator is found the tail s2 is left untouched, so s1..s2
        --would rebuild the whole input verbatim. Return s:rtrim() directly to
        --skip two full-string copies (sub(1,-33) + concat) on every line, which
        --is the dominant per-line cost when a large statement is fed line by line.
        if idx==0 then return s:rtrim(),r,idx end
        return (s:sub(1,-33)..s2):rtrim(),r,idx
    end
    return value
end

local line_terminators=(";,\\n%s*/")
env.set_endmark(nil,line_terminators)

function env.check_comment(cmd,other_parts)
    if not other_parts:find("*/",1,true) then
        return false,other_parts
    end
    return true,other_parts
end

local print_debug
local debug_group={ALL="all"}
function env.log_debug(name,...)
    if not env.set then return end
    name=name:upper()
    if not debug_group[name] then debug_group[name]=env.callee(3) end
    if not print_debug or env.set.get('debug')=="off" then return end
    local value=env.set.get('debug'):upper()
    local args={'['..name..']'}
    local n=select('#',...)
    for i=1,select('#',...) do
        local v=select(i,...)
        if v==nil then
            args[i+1]='nil'
        elseif type(v)=="table" then 
            args[i+1]=table.dump(v)
        elseif n==1 and type(v)=='function' then
            args[i+1]=v()
        else
            args[i+1]=tostring(v)
        end
    end
    if value=="ALL" or value==name then print_debug(table.unpack(args)) end
end

local function set_debug(name,value)
    value=value:upper()
    if env.grid then
        local rows=env.grid.new()
        rows:add{"Name","Source","Enabled"}
        for k,v in pairs(debug_group) do
            rows:add{k,v,k==value and "Yes" or "No"}
        end
        rows:sort(1,true)
        rows:print()
    end
    return value
end

local function set_cache_path(name,path)
    path=path:gsub("%$",'_')
    path=env.join_path(path,"")
    env.checkerr(os.exists(path)=='directory',"No such path: "..path)
    set_env(env,"_CACHE_PATH",path,true)
    env['_CACHE_BASE']=path
    return path
end

function env.run_luajit()
    console:suspend(true)
    pcall(os.execute,'cd "'..env.LIB_PATH..'" && .'..env.PATH_DEL..'luajit')
    console:suspend(false)
end

function env.set_option(name,value)
    if name=='MOUSE' then
        console:enableMouse(value)
    elseif name=="TRACEVM" then
        value=tonumber(value)
        if not value then return end
        java.trace(value)
    else
        console:enableBracketedPaste(value)
    end
    return value
end

function env.onload(...)
    local args={...}
    if #args==1 and type(args[1])=='table' then args=args[1] end
    env.__ARGS__=args
    env.IS_ENV_LOADED=false
    local err
    for _,v in ipairs({'jit','ffi','bit'}) do   
        if v=="jit" then
            table.new=require("table.new")
            table.clear=require("table.clear")
            env.jit.on()
            env.jit.profile=require("jit.profile")
            env.jit.util=require("jit.util")
            err,env.buffer=pcall(require,"string.buffer")
            if not err then env.buffer=nil end
            env.jit.opt.start(
                "maxtrace=10000",   
                "maxrecord=8000",   
                "hotloop=5",       
                "maxside=200",     
                "maxsnap=1000"
            )
            clear=table.clear
        elseif v=='ffi' then
            env.ffi=require("ffi")
        end
    end

    local path=debug.getinfo(1, "S").source:sub(2):gsub('[%w%.]+$','init.lua')
    local init,err=loadfile(path)
    if not init then error(err) end
    env.init=init()
    env.init.init_path(env)

    --Windows: conhost grants one command-history buffer per attached process, capped by
    --NumberOfHistoryBuffers (default 4). dbcli's own process chain consumes most of them,
    --so a handed-over child (HOST '!cmd', subsystem '-n') attaches with no free buffer and
    --its UP/DOWN/F7 history recall silently fails. Raise the cap once at startup, before any
    --child is spawned, so every child inherits a usable buffer (child-side setting is too late).
    if env.IS_WINDOWS and env.ffi then --and tostring(terminal):find('^WinSysTerminal')
        pcall(function()
            local ffi=env.ffi
            ffi.cdef[[
            typedef struct { unsigned int cbSize; unsigned int HistoryBufferSize; unsigned int NumberOfHistoryBuffers; unsigned int dwFlags; } CONSOLE_HISTORY_INFO;
            int GetConsoleHistoryInfo(CONSOLE_HISTORY_INFO*);
            int SetConsoleHistoryInfo(const CONSOLE_HISTORY_INFO*);
            ]]
            local hi=ffi.new("CONSOLE_HISTORY_INFO")
            hi.cbSize=ffi.sizeof("CONSOLE_HISTORY_INFO")
            --Windows Terminal runs the app on a ConPTY pseudoconsole whose GetConsoleHistoryInfo
            --returns a non-zero dwFlags; SetConsoleHistoryInfo rejects any non-zero dwFlags with
            --ERROR_INVALID_PARAMETER(87), so the cap raise silently fails there (conhost returns
            --dwFlags=0 and succeeds). Zero it before Set so the raise takes effect in both hosts.
            if ffi.C.GetConsoleHistoryInfo(hi)~=0 and hi.NumberOfHistoryBuffers<32 then
                hi.dwFlags=0
                hi.NumberOfHistoryBuffers=32
                ffi.C.SetConsoleHistoryInfo(hi)
            end
        end)
    end
   
    os.setlocale('',"all")
    env.set_command(nil,"EXIT","#Exit environment, including variables, modules, etc",env.exit,false,1)
    env.set_command(nil,"RELOAD","Reload environment, including variables, modules, etc",env.reload,false,1)
    env.set_command({nil,"LUAJIT","#Switch to luajit interpreter, press Ctrl+Z to exit.",env.run_luajit,false,1,is_blocknewline=true})
    env.set_command(nil,"-P","#Test parameters. Usage: -p <command> [<args>]",env.testcmd,'__SMART_PARSE__',2)

    env.init.onload(env)
    if env.uv and env.uv.chdir then env.uv.chdir(env._CACHE_PATH) end
    
    env.set_prompt(nil,prompt_stack._base,nil,0)
    if env.set and env.set.init then
        env.set.init({"Prompt","SQLPROMPT","SQLP"},prompt_stack._base,function(n,v,d) env.set_prompt('manual',v,d) end,
                  "core","Define command's prompt, if value is 'timing' then will record the time cost(in second) for each execution.")
        env.set.init({"sqlterminator","END_MARKERS"},line_terminators,env.set_endmark,
                  "core","Define the symbols to indicate the end input the cross-lines command. ")
        env.set.init("Debug",'off',set_debug,"core","Indicates the option to print debug info, 'all' for always, 'off' for disable, others for specific modules.")
        env.set.init("OnErrExit",'on',nil,"core","Indicates whether to continue the remaining statements if error encountered.","on,off")
        env.set.init("TEMPPATH",'cache',set_cache_path,"core","Define the dir to store the temp files.","*")
        --env.set.init("Status",console:getScreenWidth()==console:getBufferWidth() and 'on' or 'off',env.set_title,"core","Display the status bar","on,off")
        env.set.init("Status", 'off',env.set_title,"core","Display the status bar","on,off")
        env.set.init("SPACES",4,env.set_space,"core","Define the prefix spaces of a line","0-8")
        env.set.init("MOUSE",'off',env.set_option,"core","Enable to use mouse to navigate the cursor, and use SHIFT+Mouse to select text","on,off")
        env.set.init("BRACKETED_PASTE",'on',env.set_option,"core","Enable Bracketed Paste","on,off")
        env.set.init("TRACEVM",function() return java.trace(-1) end,env.set_option,"core","Set JVM/JNI trace level(bitand). 1:trace/2:timing/4:disable JVM trace/8:disable JNI trace/16: trace GC","0-63")
        print_debug=print
    end
    if  env.ansi and env.ansi.define_color then
        env.ansi.define_color("Promptcolor","YEL","ansi.core","Define prompt's color, type 'ansi' for more available options")
        env.ansi.define_color("ERRCOLOR","HIR","ansi.core","Define color of the error messages, type 'ansi' for more available options")
        env.ansi.define_color("PromptSubcolor","E[38;5;213m","ansi.core","Define the prompt color for subsystem, type 'ansi' for more available options")
        env.ansi.define_color("commandcolor","CYN","ansi.core","Define command line's color, type 'ansi' for more available options")
        env.ansi.define_color("UsageColor",'YEL',"ansi.core","Define color of the help usage, type 'ansi' for more available options")
    end
    if env.event then
        env.event.snoop("ON_KEY_EVENT",env.modify_command)
        env.event.callback("ON_ENV_LOADED")
    end
    env.set_command(nil,{"delimiter"},"Set statement delimiter. Usage: @@NAME {<text>|default|back}",
        function(sep) 
            if not sep then return end
            if sep:lower()=='default' or sep:lower()=='back' then
                return sep
            end
            sep=sep..',\\n%s*/,\\g'
            if #env.RUNNING_THREADS <= 3 then
                env.set.force_set("SQLTERMINATOR",sep)
            else
                env.set.doset("SQLTERMINATOR",sep)
            end
        end,false,2)
    env.set_command(nil,"/*"    ,   '#Comment',        nil   ,env.check_comment,2)
    env.set_command(nil,"--"    ,   '#Comment',        nil   ,false,2)
    env.set_command(nil,"REM"   ,   '#Comment',        nil   ,false,2)
    env.init.finalize(env)
    env.reset_title()
    console:setCommands(env.root_cmds)
    --load initial settings
    for _,v in ipairs(env.__ARGS__) do
        if v:sub(1,2) == "-D" then
            local key=v:sub(3):match("^([^=]+)")
            local value=v:sub(4+#key)
            java.system:setProperty(key,value)
        else
            v=v:gsub("="," ",1)
            local args=env.parse_args(2,v)
            if args[1] and _CMDS[args[1]:upper()] then
                env.eval_line(v..'\0')
            end
        end
    end
    env.IS_ENV_LOADED=true
    console:suspend(false)
    env.sync_status()
end

function env.unload()
    --Suspend FIRST, before the unload callbacks. A callback that touches the title (the disconnect
    --notice, for one) re-opens the status bar that env.set_title(nil,'__EXIT__') just closed, and
    --that redraw re-claims the bottom rows and walks the cursor up over the session's final lines --
    --after "exit" the next process then prints where the cursor was parked, which reads as deleted
    --lines plus residue at the prompt. Once the console is paused every setStatus is a no-op, so
    --the last thing on screen stays the last text that was printed.
    --teardown(), not suspend(true): the latter also hands the *console* to a native child, which means
    --switching its output off escape parsing. Nothing takes this console over after an unload, and the
    --callbacks below still print -- with the parsing off they arrived as literal "<-[39;49;0m    Working
    --directory changed to ..." (measured 2026-10-10, classic conhost and Windows Terminal alike).
    console:teardown()
    if env.event then env.event.callback("ON_ENV_UNLOADED") end
    local e,msg=pcall(env.init.unload,env.init.module_list,env)
    if not e then print(msg) end
    _CMDS.___ABBR___={}
    if env.jit and env.jit.flush then
        e,msg=pcall(env.jit.flush)
        if not e then print(msg) end
    end
    setmetatable(_G,nil)
end

function env.reload()
    print("Reloading environment ...")
    java.loader.ReloadNextTime=env.CURRENT_DB
    env.RELOAD_SIGNAL=true
    env.unload()
end

function env.exit()
    env.RELOAD_SIGNAL=false
    env.set_title(nil,'__EXIT__')
    print("Exited.")
    env.unload()
    java.system.exit(0)
end

function env.load_data(file,isUnpack,callback)
    env.checkerr(file,'env.load_data: filename is nil!')
    if not file:find('[\\/]') then 
        file=env.join_path(env.WORK_DIR,"data",file) 
    else
        file=env.resolve_file(file)
    end
    if type(callback)~="function" then
        local f=io.open(file,file:match('%.dat$') and "rb" or isUnpack and "rb" or "r")
        if not f then
            return {}
        end
        local txt=f:read("*a")
        f:close()
        if not txt or txt:gsub("[\n\t%s\r]+","")=="" then 
            return isUnpack~=false and {} or nil 
        end
        return isUnpack~=false and env.MessagePack.unpack(txt) or txt
    else
        env.uv.async_read(file,32*1024*1024,function(err,result)
            if err then return end
            if isUnpack~=false then result=env.MessagePack.unpack(result) end
            callback(result)
        end)
        env.uv.run()
    end
end

function env.save_data(file,txt,maxsize,is_Binary)
    if not file:find('[\\/]') then 
        file=env.join_path(env.WORK_DIR,"data",file) 
    else
        file=env.join_path(file)
    end
    local is_pack
    if type(txt)=='table' then
        env.MessagePack.set_array("always_as_map")
        txt=env.MessagePack.pack(txt)
        is_pack=true
    end
    env.checkerr(not maxsize or maxsize>=#txt,"File "..file..' is too large('..#txt..' bytes), operation is cancelled!')
    local f=io.open(file,(file:match('%.dat$') or is_pack or is_Binary==true) and 'wb' or 'w')
    if not f then
        env.raise("Unable to save "..file)
    end
    f:write(txt)
    f:close()
    return file
end

function env.write_cache(file,txt,is_Binary)
    if type(txt)~='string' then return end
    local dest=env.join_path(env._CACHE_PATH,file)
    file=dest
    local f=io.open(file,'w'..(is_Binary==true and 'b' or ''))
    if not f then
        env.raise("Unable to save "..file)
    end
    if is_Binary~=true then txt=txt:strip_ansi() end
    f:write(txt)
    f:close()
    return dest
end

function env.resolve_file(filename,ext)
    if filename:sub(1,8)=='file:///' then filename=filename:sub(9) end
    if not filename:find('[\\/]') then
        filename= env.join_path(env._CACHE_PATH,filename)
    elseif (env.IS_WINDOWS and not filename:find('^%a:')) or (not env.IS_WINDOWS and not filename:find('^/'))  then
        filename= env.join_path(env.WORK_DIR,filename)
    else
        filename= env.join_path(filename)
    end

    if ext and ext~="" then
        local exist_ext=filename:lower():match('%.([^%.\\/]+)$')
        local found=false
        if type(ext)=="table" then
            for _,v in ipairs(ext) do
                if v:lower()==exist_ext then
                    found=true
                    break
                end
            end
        else
            found=(exist_ext==ext:lower())
        end
        if not found then filename=filename..'.'..(type(ext)=="table" and ext[1] or ext) end
    end

    return filename
end

local title_list,CURRENT_TITLE={}
function env.set_space(name,value)
    value=tonumber(value)
    env.checkerr(value,"The number of spaces must be a number!");
    env.space=string.rep(' ',value)
    return value
end

local org_title=loader.originProcessTitle
env.unknown_modules={}
function env.set_title(title,value,callee)
    local titles,status,sep,enabled="",{},"    "

    if not org_title then
        org_title=env.uv.get_process_title() or ""
        loader.originProcessTitle=org_title
    end

    if value~='__EXIT__' then
        if title and title:upper()=="STATUS" and value then
            enabled=value:lower()
            if enabled=='off' then
                console:setStatus("","")
            end
            title=""
        end

        callee=env.callee(callee):gsub("#%d+$","")
        --print(callee,title)
        title_list[callee]=title
        
        if not env.module_list then return end

        if not env.module_list[callee] then env.unknown_modules[callee]=title end
        for _,k in ipairs(env.module_list) do
            if env.unknown_modules[k] then 
                title_list[k],env.unknown_modules[k]=env.unknown_modules[k]
            end

            if (title_list[k] or "")~="" then
                if titles~="" then titles=titles.."    " end
                titles=titles..title_list[k]
                env.unknown_modules[k]=nil
            end
        end

        for k,_ in pairs(env.unknown_modules) do
            if (title_list[k] or "")~="" then
                if titles~="" then titles=titles.."    " end
                titles=titles..title_list[k]
            end
        end

        if not titles or titles=="" then 
            titles=(env.set.PLATFORM and env.set.get("platform"):initcap() or 'DBCLI').." - Disconnected"
        end

        if (CURRENT_TITLE~=titles and (enabled or env.set.STATUS and env.set.get("STATUS"))=="on") or enabled=='on' then
            status=titles:split('   +')
            local color=env.ansi.get_color
            console:setStatus(' '..concat(status,' '..color("HIB")..'|'..color("NOR")..' '),color("HIB")) 
        end
    else
        titles=org_title
        title_list={}
        console:setStatus(nil,nil)
    end

    if CURRENT_TITLE~=titles or enabled then
        CURRENT_TITLE=titles
        titles=enabled=="on" and "DBCLI" or titles or ""
        local err,rtn=pcall(env.uv.set_process_title,titles)
        if (not err or rtn~=0) and not env.IS_WINDOWS and env.printer then
            if env.PLATFORM=='mac' then
                 env.printer.write( "\27]0;"..titles.."\7")
            else
                local term=os.getenv("TERM")
                if term then
                    env.printer.write("\27]2;"..titles.."\7\27[1K\27[1G")
                end
            end
        end
    end
    
    return enabled
end

function env.reset_title()
    title_list={}
    env.set_title()
end

--The Java Console outlives an environment reload (set database/RELOAD): its JLine Status still holds the
--previous environment's bar. Reconcile the bar with this environment after the console is resumed: an
--"on" Status repaints it with this environment's title; an "off" Status closes it, so the old title
--cannot survive as a zombie row (and a persisted `set -p status on` gets the new title, not the old one).
function env.sync_status()
    if not env.set or not env.set.STATUS then return end
    if env.set.get("STATUS") == "on" then
        CURRENT_TITLE = nil
        env.reset_title()
    else
        console:setStatus("", "")
    end
end

function env.ask(question,range,default)
    local isValid,desc,value=true,question
    --env.printer.write(desc..': ')
    env.IS_ASKING=question
    value,env.IS_ASKING=console:readLine(env.space..desc..": ",default and (env.ansi.get_color('HEADCOLOR')..default)),nil
    value=value and env.ansi.strip_ansi(value:trim()) or ""

    value=value:gsub('\\([0-9]+)',function(x) return string.char(tonumber(x)) end)
    value=value:gsub('(0x[0-9a-fA-F][0-9a-fA-F]?)',function(x) return string.char(tonumber(string.format("%d",x))) end)
   
    if value=="" then
        if env.isInterrupted then
            env.checkerr(false,"Operation is cancelled.")
        end
        if default~=nil then return default end
        isValid=false
    elseif range and range ~='' then
        local lower,upper=range:match("([%-%+]?%d+)%s*%-%s*([%-%+]?%d+)")
        if lower then
            value,lower,upper=tonumber(value),tonumber(lower),tonumber(upper)
            if not value or not (value>=lower and value<=upper) then
                isValid=false
            end
        elseif range:find(",") then
            local match=0
            local v=value:lower()
            for k in range:gmatch('([^,%s]+)') do
                if v==k:lower() then
                    match=1
                end
            end
            if match==0 then
                isValid=false
            end
        elseif not value:match(range) then
            isValid=false
        end
    end

    if isValid then return value end
    return env.ask(question,range,default)
end

function env.join_path(base,...)
    local paths,is_trim={base,...}
    if paths[#paths]==true then 
        is_trim=true
        table.remove(paths,#paths)
    end
    local path=concat(paths,env.PATH_DEL)
    if path:sub(1,8)=='file:///' then path=path:sub(9) end
    path=path:gsub('[\\/]+',env.PATH_DEL):gsub('(%$[%w_]+)',function(p)
        local p1=os.getenv(p:sub(2))
        return p1 or p
    end)
    if env.uv then
        path=path:gsub('^~',env.uv.os.homedir())
    end
    if is_trim then
        path=path:gsub('[\\/]+$','')
    end
    return path
end

return env