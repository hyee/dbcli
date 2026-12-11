local ver=os.getenv("OSVERSION")
local table,math,type,tonumber,os,pcall=table,math,type,tonumber,os,pcall
local uv,env={},env
local u=_G.luv or env.luv or require("luv") 
local index,pos,found
local modules={poll=1,loop=1,timer=1,prepare=1,check=1,idle=1,async=1,tcp=1,pipe=1,tty=1,udp=1,fs_event=1,fs_poll=1,fs=1,thread=1,os=1,signal=1}
local sep=_G.jit.os=='windows' and '\\' or '/'
for k,v in pairs(modules) do uv[k]={} end
for name,method in pairs(u) do
    local prefix,n=name:match('^([^_]+)_(.+)')
    if prefix=='fs' and (name:find('^fs_event') or name:find('^fs_poll')) then
        prefix,n=name:match('^(fs_[^_]+)_(.+)')
    end
    if type(uv[prefix or ''])=='table' then
        uv[prefix][n]=method
    else
        prefix=name:match('^new_(.+)$')
        if type(uv[prefix or ''])=='table' then
            uv[prefix].new=method
        elseif not prefix and type(uv[name])=='table' then
            uv[name].new=method
        else
            uv[name]=method
        end
    end
end

function os.exists(file,ext)
    if not file then return end
    if type(file)=="string" then
        file=file:gsub('^"(.*)"$','%1')
    end
    file=env.resolve_file(file)
    local attr=uv.fs.stat(file)
    if not attr and type(ext)=="string" then
        file=file..'.'..ext
        attr=uv.fs.stat(file)
    end
    return attr and attr.type,attr and file
end

function os.read(file,size)
    local fd = uv.fs.open(file, 'r', tonumber('644', 8))
    env.checkerr(fd,'file "%s" doese not exist!',file)
    if not size then
        local stat = assert(uv.fs.fstat(fd))
        size=stat.size
    end
    local chunk = assert(uv.fs.read(fd, size, 0))
    uv.fs.close(fd)
    return chunk
end

if not io._uv_type then io._uv_type=io.type end
function io.type(h)
    if type(h)=='table' and rawget(h,'__uvfile') then
        return rawget(h,'__closed') and 'closed file' or 'file'
    end
    return io._uv_type(h)
end

function os.open(file,mode)
    if type(file)=="string" then
        file=file:gsub('^"(.*)"$','%1')
    end
    file=env.resolve_file(file)
    local fd,err=uv.fs.open(file,'r',tonumber('644',8))
    if not fd then return nil,err end
    local file_pos,unread,closed=0,'',false
    local obj={__uvfile=true,path=file}
    function obj:close()
        if closed then return end
        closed=true
        obj.__closed=true
        uv.fs.close(fd)
    end
    function obj:seek(whence,offset)
        if closed then return nil,'closed' end
        whence=whence or 'cur'
        offset=offset or 0
        local cur=file_pos-#unread
        if whence=='set' then
            cur=offset
        elseif whence=='cur' then
            cur=cur+offset
        elseif whence=='end' then
            local st=uv.fs.fstat(fd)
            if not st then return nil end
            cur=st.size+offset
        else
            return nil,'invalid whence'
        end
        if cur<0 then cur=0 end
        if cur~=file_pos-#unread then
            unread,file_pos='',cur
        end
        return cur
    end
    function obj:read(fmt)
        if closed then return nil end
        fmt=fmt or '*l'
        if fmt=='*a' or fmt=='a' then
            local st=uv.fs.fstat(fd)
            if not st then return nil end
            local rest=unread
            unread=''
            local need=st.size-file_pos
            if need>0 then
                local chunk=uv.fs.read(fd,need,file_pos)
                file_pos=file_pos+(chunk and #chunk or 0)
                if chunk then rest=rest..chunk end
            end
            return rest
        end
        if fmt=='*l' or fmt=='l' then
            while true do
                local nl=unread:find('\n',1,true)
                if nl then
                    local line=unread:sub(1,nl-1)
                    unread=unread:sub(nl+1)
                    return line
                end
                local chunk=uv.fs.read(fd,65536,file_pos)
                if not chunk or #chunk==0 then
                    if unread=='' then return nil end
                    local line=unread
                    unread=''
                    return line
                end
                file_pos=file_pos+#chunk
                unread=unread..chunk
            end
        end
        if type(fmt)=='number' then
            local n=fmt
            if n<=0 then return '' end
            if #unread>=n then
                local s=unread:sub(1,n)
                unread=unread:sub(n+1)
                return s
            end
            local s=unread
            unread=''
            local chunk=uv.fs.read(fd,n-#s,file_pos)
            if chunk and #chunk>0 then
                file_pos=file_pos+#chunk
                s=s..chunk
            end
            if s=='' then return nil end
            return s
        end
        return nil
    end
    function obj:lines()
        return function() return self:read('*l') end
    end
    return obj
end

local function noop() end
function uv.async_read(path, maxsize, callback,...)
    local fd, onStat, onRead, onChunk, pos, chunks
    local args={...}
    local len=#args
    local function res(err,text)
        if fd then
            u.fs_close(fd,nil)
        end
        args[len+1],args[len+2]=err or false,text
        local done,result=pcall(callback,table.unpack(args))
        if not done then
            env.warn(result)
            result=''
        end
        return result
    end

    if (maxsize or 0)<=0 then
        maxsize=1024*1024*1024
    end
    

    local function onRead(err, chunk)
        return res(err, chunk)
    end

    local function onChunk(err, chunk)
        if err then
            return res(err)
        end
        if chunk and #chunk > 0 then
            chunks[#chunks + 1] = chunk
            pos = pos + #chunk
            if pos<maxsize then
                return u.fs_read(fd, math.min(maxsize-pos,4*1024*1024), pos, onChunk)
            end
        end
        return res(nil, #chunks==1 and chunks[1] or table.concat(chunks))
    end

    local function onStat(err, stat)
        if err then return onRead(err) end
        if stat.size > 0 then
            u.fs_read(fd, math.min(maxsize,stat.size), 0, onRead)
        else
          -- the kernel lies about many files.
          -- Go ahead and try to read some bytes.
            pos = 0
            chunks = {}
            u.fs_read(fd, math.min(maxsize,4*1024*1024), 0, onChunk)
        end
    end

    u.fs_open(path, "r", 438 --[[ 0666 ]], function (err, result)
        if err then return res(err) end
        fd = result
        u.fs_fstat(fd, onStat)
    end)
end

local binaries={class=1,jar=1,exe=1,dll=1,so=1,gif=1,html=1,zip=1,['7z']=1,chm=1,mnk=1,dat=1,pack=1}

local function comp(a,b)
    if a.depth~=b.depth then return a.depth<b.depth end
    return a.fullname:lower()<b.fullname:lower()
end

function os.list_dir(path,ext,depth,read_func,filter,is_skip_binary)
    local filenames=table.new(1024,0)
    local dirs={}
    local fullname,name
    local opened=0
    if ext=='' then ext=nil end
    if ext and ext~='*' and ext:sub(1,1)~='.' then ext='.'..ext:lower() end
    depth=tonumber(depth) or 99
    filenames.opened=0
    if type(path)=="table" then
        local paths={}
        for index,subdir in ipairs(path) do
            if type(subdir)=='table' then
                for k,v in pairs(subdir) do
                    if not paths[subdir] then
                        paths[subdir],dirs[#dirs+1]=1,{v,10000*index+1}
                    end
                end
            else
                if not paths[subdir] then
                    paths[subdir],dirs[#dirs+1]=1,{subdir,10000*index+1}
                end
            end
        end
    else
        dirs[1]={path,1}
    end

    local function set_text(index,status,text)
        if status then
            io.write('Error on reading '..filenames[index].fullname..': '..status..'\n')
            return
        end
        local err
        filenames[index].data=text
        if type(read_func)=='function' then 
            err,filenames[index].data=pcall(read_func,'ON_READY',filenames[index])
            if not err then 
                print(filenames[index].data) 
                error()
            end 
        end
    end

    local function push_file(fullname,name,typ,depth)
        local ext=name:lower():match('([^%.//\\]+)$')
        if is_skip_binary then
            if binaries[ext] then return end
        end
        local file={fullname=env.join_path(fullname),name=name,type=typ,depth=depth%10000,shortname=name:gsub('(%.[^%.\\/]*)$','')}
        local is_allow,err
        if type(read_func)=="function" then 
            err,is_allow=pcall(read_func,'ON_SCAN',file)
            if not err then print(is_allow);error() end 
            if not is_allow then return end
        end
        filenames[#filenames+1]=file
        if read_func and typ=='file' then
            if opened>512 then
                uv.run()
                opened*=0
            end
            opened+=1
            uv.async_read(file.fullname,tonumber(read_func) or tonumber(is_allow) or 4*1024*1024,set_text,#filenames)
        end
    end

    local function scan(p,d)
        local req = uv.fs.scandir(p)
        while true do
            local ent,typ
            typ,ent=os.exists(p,ext and ext:sub(2))
            if not typ then break end
            if typ~='directory' then
                push_file(ent,ent:match('[^\\/]+$'),typ,d)
                break
            end
            ent, typ = uv.fs.scandir_next(req)
            if not ent then break end
            if type(ent) == "table" then
                fullname,name,typ=p .. '/' .. ent.name,ent.name, ent.type
            else
                fullname,name=p .. '/' .. ent,ent
            end

            fullname=fullname:gsub("([\\/]+)",env.PATH_DEL)
            if (typ or "") == "" then typ=os.exists(fullname) end
            if typ=='directory' then
                dirs[#dirs+1]={fullname,d+1}
            elseif (not ext) or ext=='*' or name:sub(-#ext):lower()==ext then
                if not filter or name:find(filter) then
                    push_file(fullname,name,typ,d)
                end
            end
        end
    end

    while true do
        local p=table.remove(dirs,1)
        if not p or p[2]%10000>depth then break end
        scan(p[1],p[2])
    end
    uv.run()
    table.sort(filenames,comp)
    return filenames
end

return uv