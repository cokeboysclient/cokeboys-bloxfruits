local __CB_API=(function()
 
local api={}
local function integer(x) return type(x)=="number" and x==x and x>=0 and x<9007199254740991 and x%1==0 end
local function finite(x) return type(x)=="number" and x==x and x>-math.huge and x<math.huge end
local function keyShape(x) return type(x)=="string" and #x>=24 and #x<=128 and x:match("^[a-f0-9]+$")~=nil end
local function identifier(x) return type(x)=="string" and #x==20 and x:match("^%d+$")~=nil end
local function exact(x,fields)
    if type(x)~="table" or getmetatable(x)~=nil then return false end
    local n=0 for _ in pairs(x) do n+=1 end
    if n~=#fields then return false end
    for _,field in ipairs(fields) do if rawget(x,field)==nil then return false end end
    return true
end
local function result(decision,code) return {decision=decision,code=code,retainSavedKey=true} end
local function current(owner)
    local ok,value=pcall(owner)
    return ok and value==true
end
local function subjectValid(x)
    return exact(x,{"username","hwid"}) and type(x.username)=="string" and #x.username>=1 and #x.username<=32
        and x.username:match("^[%w_]+$")~=nil and type(x.hwid)=="string" and #x.hwid>=1 and #x.hwid<=256
        and x.hwid:match("^[%w_.:%-]+$")~=nil
end
local function targetCopy(target)
    assert(exact(target,{"product","family","mode","pairId","hubId","scriptId","targetId","wrapperProtocol"}),"Incomplete compiled native target")
    assert(target.product=="pvp" and target.family=="native" and (target.mode=="full" or target.mode=="lite")
        and identifier(target.hubId) and identifier(target.scriptId),"Invalid native target")
    for _,field in ipairs({"pairId","targetId","wrapperProtocol"}) do
        assert(type(target[field])=="string" and #target[field]>=1 and #target[field]<=80
            and target[field]:match("^[%w_-]+$")~=nil,"Invalid compiled identity")
    end
    return table.freeze(table.clone(target))
end

 
 
function api.newBoundedRequest(options)
    assert(type(options)=="table" and type(options.clock)=="function" and type(options.task)=="table"
        and type(options.task.spawn)=="function" and type(options.task.wait)=="function"
        and type(options.task.cancel)=="function","Missing bounded request dependencies")
    local clock,scheduler=options.clock,options.task
    local pending={}
    local function cancel(record)
        record.cancelled=true record.settled=true record.response=nil
        local thread=record.thread
        if type(thread)=="thread" and thread~=coroutine.running() and coroutine.status(thread)~="dead" then pcall(scheduler.cancel,thread) end
        pending[record]=nil
    end
    local function call(sender,request,seconds,owner)
        assert(type(sender)=="function" and type(owner)=="function" and finite(seconds) and seconds>0 and seconds<=75,"Invalid request contract")
        if not current(owner) then return false,nil,"cancelled" end
        local start=clock()
        if not finite(start) then return false,nil,"clock" end
        local record={settled=false,callOk=false} pending[record]=true
        local thread=scheduler.spawn(function()
            local ok,value=pcall(sender,request)
            if record.settled then return end
            record.callOk,record.response,record.settled=ok,value,true
        end)
        record.thread=thread
        while true do
            local now=clock()
            local reason=not current(owner) and "cancelled" or not finite(now) and "clock"
                or (now<start or now-start>=seconds) and "timeout" or nil
            if reason then
                cancel(record)
                return false,nil,reason
            end
            if record.settled then
                pending[record]=nil
                if record.cancelled then return false,nil,"cancelled" end
                if record.callOk then return true,record.response,nil end
                return false,nil,"transport"
            end
            scheduler.wait(0.05)
        end
    end
     
     
    return call,function() for record in pairs(pending) do cancel(record) end end
end

 
 
function api.newPrecheck(options)
    options=table.freeze(table.clone(options))
    local target=targetCopy(options.target)
    assert(type(options.request)=="function" and type(options.bounded)=="function" and type(options.decode)=="function"
        and type(options.encode)=="function" and type(options.clock)=="function" and integer(options.placeId)
        and finite(options.requestSeconds) and options.requestSeconds>0 and options.requestSeconds<=15
        and finite(options.budgetSeconds) and options.budgetSeconds>=options.requestSeconds and options.budgetSeconds<=75,"Invalid precheck dependencies")
    local function parse(response)
        if type(response)~="table" then return nil,nil end
        local status=tonumber(response.StatusCode or response.status_code or response.Status or response.status)
        local body=response.Body or response.body
        if type(body)~="string" or #body<2 or #body>65536 then return status,nil end
        local ok,data=pcall(options.decode,body)
        return status,ok and type(data)=="table" and data or nil
    end
    local busy,revision=false,0
    local function run(key,owner)
        if not keyShape(key) or type(owner)~="function" then return result("deny","input") end
        if not current(owner) then return result("cancelled","owner") end
        local started=options.clock()
        if not finite(started) then return result("unavailable","clock") end
        local function send(url,method,body)
            local now=options.clock()
            if not finite(now) or now<started then return nil,nil,"clock" end
            local remaining=options.budgetSeconds-(now-started)
            if remaining<=0 then return nil,nil,"timeout" end
            local request={Url=url,url=url,Method=method,method=method,Headers={["Content-Type"]="application/json",["Cache-Control"]="no-store"}}
            if body~=nil then request.Body=body request.body=body end
            local ok,response,reason=options.bounded(options.request,request,math.min(options.requestSeconds,remaining),owner)
            if not current(owner) then return nil,nil,"cancelled" end
            if not ok then return nil,nil,reason or "transport" end
            local status,data=parse(response)
            if not current(owner) then return nil,nil,"cancelled" end
            return status,data,nil
        end
        local node
        for _,seed in ipairs({"eu-1","us-1"}) do
            local status,data,reason=send("https://"..seed..".luaprot.net/api/v1/nodes/get","GET")
            if reason=="cancelled" then return result("cancelled","owner") end
            if status==200 and type(data)=="table" and type(data.node)=="string" and #data.node>=1 and #data.node<=63
                and data.node:match("^[a-z0-9][a-z0-9%-]*$") and data.node:sub(-1)~="-" then node=data.node break end
        end
        if not node then return result("unavailable","node") end
        local ok,body=pcall(options.encode,{scriptId=target.scriptId,key=key,placeId=options.placeId})
        if not ok or type(body)~="string" or #body<2 or #body>4096 then return result("unavailable","encoding") end
        local status,data,reason=send("https://"..node..".luaprot.net/api/v1/sdk/check","POST",body)
        if reason=="cancelled" then return result("cancelled","owner") end
         
        if (type(status)=="number" and status>=500) or (status==nil and reason~="clock") then
            local pause=options.wait or (type(task)=="table" and task.wait)
            if type(pause)=="function" then pcall(pause,0.75) end
            if not current(owner) then return result("cancelled","owner") end
            status,data,reason=send("https://"..node..".luaprot.net/api/v1/sdk/check","POST",body)
            if reason=="cancelled" then return result("cancelled","owner") end
        end
         
         
        if (status==400 or status==401 or status==403) and type(data)=="table" and type(data.status)=="string" and data.status~="VALID" then
            local codes={INVALID="key-invalid",EXPIRED="key-expired",HWID_NOT_MATCH="wrong-device"}
            return result("deny",codes[data.status] or "access-not-confirmed")
        end
        if status~=200 or type(data)~="table" or type(data.status)~="string" then return result("unavailable","provider") end
         
        if data.status~="VALID" then return result("unavailable","not-confirmed") end
        if type(data.keyData)~="table" or not integer(data.keyData.expire) or type(data.keyData.premium)~="boolean" then
            return result("unavailable","schema")
        end
        local response=result("prechecked","native-sdk")
        response.scriptId=target.scriptId
         
        return response
    end
    return table.freeze({Check=function(key,owner)
        if busy then return result("unavailable","precheck-pending") end
        if type(owner)~="function" then return result("deny","input") end
        local attempt=revision
        busy=true
        local ok,value=pcall(run,key,function() return attempt==revision and current(owner) end)
        if attempt==revision then busy=false end
        if attempt~=revision then return result("cancelled","owner") end
        if not ok then return result("unavailable","adapter") end
        return value
    end,CancelPending=function() revision+=1 busy=false end})
end

 
 
function api.newProtectedGate(options)
    options=table.freeze(table.clone(options))
    local target=targetCopy(options.target)
    assert(keyShape(options.authenticatedKey) and subjectValid(options.subject)
        and type(options.readRuntime)=="function" and type(options.readPolicy)=="function"
        and type(options.nonce)=="function" and type(options.clock)=="function"
        and finite(options.policySeconds) and options.policySeconds>0 and options.policySeconds<=15
        and type(options.bounded)=="function","Invalid protected gate context")
    local key,subject=options.authenticatedKey,table.freeze(table.clone(options.subject))
    local snapshotOk,snapshot=pcall(options.readRuntime)
    assert(snapshotOk and exact(snapshot,{"scriptId","fingerprint"}) and snapshot.scriptId==target.scriptId
        and type(snapshot.fingerprint)=="string" and #snapshot.fingerprint>=1 and #snapshot.fingerprint<=256,"Native context not authenticated")
    local fingerprint=snapshot.fingerprint
    local dead,busy,revision=false,false,0
    local function check(candidateKey,candidateSubject,owner)
        if type(owner)~="function" or not current(owner) then return result("cancelled","owner") end
        if dead then return result("deny","context-retired") end
        if candidateKey~=key or not subjectValid(candidateSubject) or candidateSubject.username~=subject.username or candidateSubject.hwid~=subject.hwid then
            return result("deny","context-mismatch")
        end
        if busy then return result("unavailable","policy-pending") end
        local attempt=revision
        local runtimeOk,runtime=pcall(options.readRuntime)
        if not runtimeOk or not exact(runtime,{"scriptId","fingerprint"}) or runtime.scriptId~=target.scriptId
            or runtime.fingerprint~=fingerprint then return result("unavailable","native-context") end
         
        local nonceOk,nonce=pcall(options.nonce)
        if not nonceOk or type(nonce)~="string" or #nonce~=43 or not nonce:match("^[%w_-]+$") then return result("unavailable","nonce") end
        local request={subject={username=subject.username,hwid=subject.hwid},requestId=nonce}
        busy=true
        local callOk,response,reason=options.bounded(options.readPolicy,request,options.policySeconds,function() return attempt==revision and current(owner) end)
        if attempt==revision then busy=false end
        if not current(owner) then return result("cancelled","owner") end
        if dead then return result("deny","context-retired") end
        if attempt~=revision then return result("cancelled","owner") end
        if reason=="cancelled" then return result("cancelled","owner") end
        if not callOk or not exact(response,{"protocol","requestId","subject","checkedAt","allowed"})
            or response.protocol~="cb-native-policy-v1" or response.requestId~=nonce or not subjectValid(response.subject)
            or response.subject.username~=subject.username or response.subject.hwid~=subject.hwid
            or not integer(response.checkedAt) or type(response.allowed)~="boolean" then
             
            return result("allow","policy-unanswered")
        end
        if not response.allowed then return result("deny","policy") end
        return result("allow","native-and-policy")
    end
    return table.freeze({Check=check,CancelPending=function() revision+=1 busy=false end,
        Retire=function() revision+=1 busy=false dead=true end})
end

 
function api.newPolicyTransport(options)
    options=table.freeze(table.clone(options))
    assert(type(options.request)=="function" and type(options.encode)=="function" and type(options.decode)=="function"
        and type(options.policyUrl)=="string" and #options.policyUrl<=256
        and options.policyUrl:match("^https://[a-z0-9][a-z0-9%.%-]*/native%-policy/v1$")~=nil,"Invalid policy transport")
    return function(request)
        if not exact(request,{"subject","requestId"}) or not subjectValid(request.subject)
            or type(request.requestId)~="string" or #request.requestId~=43 or not request.requestId:match("^[%w_-]+$") then return nil end
        local ok,body=pcall(options.encode,{username=request.subject.username,hwid=request.subject.hwid,requestId=request.requestId})
        if not ok or type(body)~="string" or #body<2 or #body>4096 then return nil end
        local sent,response=pcall(options.request,{Url=options.policyUrl,url=options.policyUrl,Method="POST",method="POST",
            Headers={["Content-Type"]="application/json",["Cache-Control"]="no-store"},Body=body,body=body})
        if not sent or type(response)~="table" then return nil end
        local status=tonumber(response.StatusCode or response.status_code or response.Status or response.status)
        local raw=response.Body or response.body
        if status~=200 or type(raw)~="string" or #raw<2 or #raw>4096 then return nil end
        local decoded,data=pcall(options.decode,raw)
        if not decoded or type(data)~="table" then return nil end
        return data
    end
end

 
function api.newTimeDisplay(clock)
    assert(type(clock)=="function","Missing display clock")
    local expiresMono,lastNow
    return table.freeze({Sample=function(seconds)
        local now=clock()
        if not finite(now) or lastNow and now<lastNow then expiresMono=nil return nil end
        lastNow=now
        if finite(seconds) and seconds>0 and seconds<=315360000 then
            local candidate=now+seconds
            expiresMono=expiresMono and math.min(expiresMono,candidate) or candidate
        end
        if expiresMono==nil then return nil end
        return math.max(0,math.ceil(expiresMono-now))
    end})
end
return table.freeze(api)

end)()
local __CB_COORDINATOR=(function()
local function install(environment, getJob, pair)
    local version="cb-pvp-factory-v1"
    local fields={"product","mode","pairId","wrapperProtocol","targetId","scriptId","sourceId"}
    local function identityMatches(a,b)
        if type(a)~="table" or type(b)~="table" then return false end
        for _,field in ipairs(fields) do if a[field]~=b[field] then return false end end
        return true
    end
    assert(type(environment)=="table" and type(getJob)=="function" and type(pair)=="table","Invalid foundation context")
    local compiled={}
    for _,mode in ipairs({"full","lite"}) do
        local item=pair[mode]
        assert(type(item)=="table" and item.product=="pvp" and item.mode==mode
            and item.wrapperProtocol==version,"Invalid foundation identity")
        compiled[mode]=table.clone(item)
        for _,field in ipairs(fields) do
            assert(type(item[field])=="string" and #item[field]>0 and #item[field]<=128,"Invalid foundation identity")
        end
    end
    assert(compiled.full.pairId==compiled.lite.pairId and compiled.full.scriptId~=compiled.lite.scriptId
        and compiled.full.targetId~=compiled.lite.targetId,"Invalid foundation pair")
    local job=tostring(getJob())
    local existing=rawget(environment,"__CokeboysPvPRuntimeV1")
    if existing~=nil then
        assert(type(existing)=="table" and existing.Version==version and type(existing.Matches)=="function"
            and existing.Matches(job,compiled)==true,"Existing runtime requires rejoin")
        return existing
    end

    local slots,current,generation={},nil,0
    local switch,activate
    local function inJob() return tostring(getJob())==job end
    local function legacyPresent()
        return environment.CokeboysScriptLoaded==true or environment.__CokeboysLoaderController~=nil
            or environment.__CokeboysLuaProtSession~=nil
    end
    local function owns(record) return inJob() and current==record end
    local function active(record)
        return owns(record) and (record.phase=="starting" or record.phase=="ready" or record.phase=="capturing")
    end
    local function verifyAndRelease(record)
        if not owns(record) then return false,"stale-owner" end
        if type(record.verify)~="function" then record.phase="blocked" return false,"cleanup-unverified" end
        record.phase="checking"
        local ok,clean=pcall(record.verify)
        if not owns(record) then return false,"stale-owner" end
        if not ok or clean~=true then record.phase="blocked" return false,"cleanup-unverified" end
        record.phase="retired"
        current=nil
        record.config=nil
        return true
    end
    local function unload(record)
        if not owns(record) then return false,"stale-owner" end
        if record.phase=="stopping" or record.phase=="checking" then return false,"cleanup-pending" end
        record.phase="stopping"
        local cleanup=record.unload or record.cancel
        if type(cleanup)~="function" then record.phase="blocked" return false,"cleanup-unavailable" end
        local ok=pcall(cleanup)
        if record.phase=="retired" then return true end
        if not owns(record) then return false,"stale-owner" end
        if not ok then record.phase="blocked" return false,"cleanup-unverified" end
        return verifyAndRelease(record)
    end
    local function snapshot()
        local result={protocol=version,jobMatches=inJob(),pairId=compiled.full.pairId,generation=generation,
            currentMode=current and current.mode or nil,phase=current and current.phase or "idle",slots={}}
        for _,mode in ipairs({"full","lite"}) do
            result.slots[mode]=slots[mode] and slots[mode].state or "unused"
        end
        return result
    end
    activate=function(mode,key,config)
        local slot=slots[mode]
        if not inJob() then return false,"rejoin-required" end
        if not slot or slot.state~="registered" then return false,"not-prepared" end
        if current then
            if current.mode==mode and current.phase=="ready" then
                if type(current.focus)=="function" then pcall(current.focus) end
                return false,"already-active"
            end
            return false,"runtime-pending"
        end
        if legacyPresent() then return false,"legacy-active" end
        if type(key)~="string" or #key<1 or #key>128 then return false,"key-required" end
        generation+=1
        local record={mode=mode,generation=generation,phase="starting",config=config}
        current=record
        local control={
            IsCurrent=function() return active(record) end,
            Owns=function() return owns(record) end,
            Mode=mode,
            Generation=generation,
            BindAuth=function(cancel,verify,focus)
                if not active(record) or type(cancel)~="function" or type(verify)~="function" then return false end
                record.cancel=cancel record.verify=verify record.focus=focus
                return true
            end,
            BindRuntime=function(cleanup,capture)
                if not active(record) or type(cleanup)~="function" or type(capture)~="function" then return false end
                record.unload=cleanup record.capture=capture
                return true
            end,
            Ready=function()
                if not active(record) or record.phase~="starting" or type(record.unload)~="function"
                    or type(record.cancel)~="function" or type(record.verify)~="function" then return false end
                record.phase="ready"
                return true
            end,
            Fail=function()
                if owns(record) and record.phase~="stopping" and record.phase~="checking" then record.phase="blocked" end
                return false
            end,
            CleanupComplete=function() return verifyAndRelease(record) end,
            TakeConfig=function()
                if not active(record) then return nil end
                local value=record.config record.config=nil return value
            end,
            RequestSwitch=function(destination,candidateKey)
                if not owns(record) or record.phase~="ready" then return false,"stale-owner" end
                return switch(destination,candidateKey)
            end,
        }
        local ok=pcall(slot.start,key,table.freeze(control))
        if not ok and owns(record) then record.phase="blocked" end
        if not ok then return false,"startup-uncertain" end
        if not owns(record) then return false,"startup-cancelled" end
        if record.phase=="blocked" then return false,"startup-uncertain" end
        return true,record.phase=="ready" and "ready" or "validation-started"
    end
    switch=function(mode,key)
        if mode~="full" and mode~="lite" then return false,"invalid-mode" end
        if not inJob() then return false,"rejoin-required" end
        if not slots[mode] or slots[mode].state~="registered" then return false,"rejoin-required" end
        local previous=current
        if not previous then return activate(mode,key) end
        if previous.mode==mode then return activate(mode,key) end
        if previous.phase~="ready" then return false,"runtime-pending" end
        if type(key)~="string" or #key<1 or #key>128 then return false,"key-required" end
        if type(previous.capture)~="function" then return false,"config-unavailable" end
        previous.phase="capturing"
        local ok,config=pcall(previous.capture)
        if not owns(previous) or previous.phase~="capturing" then return false,"stale-owner" end
        if not ok or type(config)~="string" or #config==0 then previous.phase="ready" return false,"config-unavailable" end
        previous.phase="ready"
        local clean,reason=unload(previous)
        if not clean then return false,reason end
        return activate(mode,key,config)
    end
    local facade={Version=version}
    facade.Matches=function(candidateJob,candidatePair)
        return inJob() and job==candidateJob and identityMatches(compiled.full,candidatePair.full)
            and identityMatches(compiled.lite,candidatePair.lite)
    end
    facade.Reserve=function(mode)
        if not inJob() then return nil,"rejoin-required" end
        if mode~="full" and mode~="lite" then return nil,"invalid-mode" end
        if not current and legacyPresent() then return nil,"legacy-active" end
        if slots[mode] then return nil,slots[mode].state=="registered" and "already-prepared" or "native-start-pending" end
        local ticket=table.freeze({})
        slots[mode]={ticket=ticket,state="requested"}
        return ticket
    end
     
    facade.Release=function(mode,ticket)
        local slot=slots[mode]
        if not slot or slot.state~="requested" or slot.ticket~=ticket then return false end
        slots[mode]=nil return true
    end
    facade.Register=function(identity,ticket,start)
        if not inJob() then return nil,"rejoin-required" end
        local mode=type(identity)=="table" and identity.mode or nil
        local slot=mode and slots[mode] or nil
        if not slot or slot.state~="requested" or slot.ticket~=ticket
            or not identityMatches(identity,compiled[mode]) or type(start)~="function" then return nil,"registration-mismatch" end
        slot.start=start slot.state="registered"
        local artifact={
            Prepare=function() return {identity=table.clone(compiled[mode]),prepared=true} end,
            Activate=function(key) return activate(mode,key) end,
            Unload=function()
                if not current or current.mode~=mode then return false,"not-active" end
                return unload(current)
            end,
            Focus=function()
                if current and current.mode==mode and current.phase=="ready" and type(current.focus)=="function" then
                    pcall(current.focus) return true
                end
                return false
            end,
            Snapshot=function()
                return {prepared=true,mode=mode,active=current~=nil and current.mode==mode,
                    phase=current and current.mode==mode and current.phase or "dormant"}
            end,
        }
        slot.artifact=table.freeze(artifact)
        return slot.artifact
    end
    facade.Get=function(mode) return slots[mode] and slots[mode].artifact or nil end
    facade.Switch=switch
    facade.Cancel=function() if not current then return false,"not-active" end return unload(current) end
    facade.Snapshot=snapshot
    facade=table.freeze(facade)
    environment.__CokeboysPvPRuntimeV1=facade
    return facade
end
return install

end)()
local __CB_ENTRY=(function()
 
local installCoordinator=__CB_COORDINATOR
local function copySubject(value)
    assert(type(value)=="table" and type(value.username)=="string" and value.username:match("^[%w_]+$")
        and #value.username<=32 and type(value.hwid)=="string" and #value.hwid>=1 and #value.hwid<=256,"Invalid subject")
    return table.freeze({username=value.username,hwid=value.hwid})
end
local function familyOf(key)
    if type(key)~="string" or #key>128 then return nil end
    if #key>=24 and key:match("^[a-f0-9]+$") then return "native" end
    if key:match("^COKEBOYS%-[A-Z0-9_-]+$") then return "compatible" end
    return nil
end
local function create(options)
    assert(type(options)=="table","Missing integration options")
    options=table.freeze(table.clone(options))
    assert(type(options)=="table" and type(options.environment)=="table" and type(options.getJob)=="function"
        and type(options.readSubject)=="function"
        and type(options.prepare)=="function" and type(options.save)=="function" and type(options.clear)=="function","Missing integration dependencies")
    local job=tostring(options.getJob())
    local startupStage,startupCode,startupDecision=nil,nil,nil
    local function diagnostic(stage,code)
        startupStage=stage
        startupCode=type(code)=="string" and #code<=64 and code:match("^[a-z][a-z%-]+$") and code or nil
    end
    assert(rawget(options.environment,"__CokeboysRuntimeIntegrationV1")==nil,"Entry owner already exists")
    assert(rawget(options.environment,"__CokeboysPvPRuntimeV1")==nil,"Existing coordinator requires its original owner")
    assert(options.environment.CokeboysScriptLoaded~=true and options.environment.__CokeboysLoaderController==nil
        and options.environment.__CokeboysLuaProtSession==nil and options.environment.__CokeboysLuaProtPendingStart==nil
        and options.environment.__CokeboysPublicLoaderStart==nil and options.environment.__CokeboysNativeEntryHandoffV1==nil
        and options.environment.__CokeboysCompatibleEntryHandoffV1==nil,"Existing legacy runtime/start must remain untouched")
    local subject=copySubject(options.readSubject())
    local manifest,pairsByFamily,ids={},{},{}
    for _,family in ipairs({"native","compatible"}) do
        manifest[family]={} pairsByFamily[family]={}
        for _,mode in ipairs({"full","lite"}) do
            local item=options.manifest[family][mode]
            assert(type(item)=="table" and item.product=="pvp" and item.family==family and item.mode==mode
                and item.wrapperProtocol=="cb-pvp-factory-v1","Invalid compiled target")
            for _,field in ipairs({"hubId","scriptId"}) do
                assert(type(item[field])=="string" and #item[field]==20 and item[field]:match("^%d+$"),"Invalid provider target")
            end
            for _,field in ipairs({"pairId","targetId","sourceId"}) do
                assert(type(item[field])=="string" and #item[field]>=1 and #item[field]<=128,"Invalid release identity")
            end
             
             
            assert(not ids[family..":"..item.scriptId],"Provider targets must be distinct") ids[family..":"..item.scriptId]=true
            manifest[family][mode]=table.freeze(table.clone(item))
            pairsByFamily[family][mode]=table.clone(item)
        end
        assert(manifest[family].full.hubId==manifest[family].lite.hubId
            and manifest[family].full.pairId==manifest[family].lite.pairId,"Mismatched mode pair")
    end
     
     
    for _,mode in ipairs({"full","lite"}) do
        assert(manifest.native[mode].hubId==manifest.compatible[mode].hubId and manifest.native[mode].scriptId==manifest.compatible[mode].scriptId,
            "Both key families must share one build per experience")
    end
    assert(manifest.native.full.pairId~=manifest.compatible.full.pairId,"Key families need separate pair identities")
    local phase,revision="key-entry",0
    local admitted,coordinator,slots,currentMode=nil,nil,{},nil
    local retainedConfig=nil
    local lastPolicy="unchecked"
    local facade,stop
    local function refresh()
        if (phase~="starting" and phase~="running") or not coordinator then return end
        local state=coordinator.Snapshot()
        if phase=="starting" and state.phase=="ready" then phase="running" currentMode=state.currentMode lastPolicy="allow" retainedConfig=nil
            if type(options.onStarted)=="function" and admitted then pcall(options.onStarted,admitted.family,admitted.key,subject) end
        elseif state.phase=="blocked" then phase="blocked"
        elseif phase=="running" and state.phase=="idle" then phase="key-entry" currentMode=nil end
    end
    local function inContext()
        local ok,value=pcall(options.readSubject)
        return options.environment.__CokeboysRuntimeIntegrationV1==facade and tostring(options.getJob())==job and ok and type(value)=="table"
            and value.username==subject.username and value.hwid==subject.hwid
    end
    local function cancelLocal()
        local clean=true
        if type(options.cancelRequests)=="function" then clean=pcall(options.cancelRequests) end
        for _,slot in pairs(slots) do if slot.factory then local ok=pcall(slot.factory.CancelPending) clean=ok and clean end end
        if not clean then error("Owned request cleanup unverified",0) end
    end
    local function result(ok,reason) return ok,reason end
    local function submit(key,mode,progress)
        if not inContext() then return result(false,"context-changed") end
        refresh()
        local family=familyOf(key)
        if not family or (mode~="full" and mode~="lite") then return result(false,"invalid-input") end
        if phase=="working" then return result(false,"operation-pending") end
        local running=coordinator and coordinator.Snapshot()
        if admitted and (key~=admitted.key or family~=admitted.family) then
            if running and running.phase~="idle" then return result(false,"reset-required") end
            local saved,value=pcall(options.save,key)
            phase=saved and value==true and "rejoin-saved" or "rejoin-save-failed"
            return result(false,phase=="rejoin-saved" and "rejoin-to-validate" or "save-failed-rejoin-required")
        end
        if phase=="rejoin-saved" or phase=="rejoin-save-failed" then return result(false,"rejoin-required") end
        if running and running.phase=="ready" and running.currentMode==mode then
            local artifact=coordinator.Get(mode) if artifact then artifact.Focus() end
            return result(false,"already-active")
        end
        for _,slot in pairs(slots) do if slot.pending then return result(false,"native-start-pending") end end
        if running and running.phase~="idle" and running.phase~="ready" then return result(false,"runtime-pending") end
        revision+=1 local attempt=revision
        phase="working"
        diagnostic("admission")
        startupDecision=nil
        local function owns() return revision==attempt and inContext() and phase=="working" end
        local function report(stage)
            if owns() and type(progress)=="function" then pcall(progress,stage) end
        end
        report("checking")
        if not owns() then return result(false,"cancelled") end
         
        local target=manifest[family][mode]
        if not slots[mode] then
            local ticket
            local slot={pending=true,started=false} slots[mode]=slot
            local function admitStart()
                if not owns() or slot.started then return false end
                if not coordinator then coordinator=installCoordinator(options.environment,options.getJob,pairsByFamily[family]) end
                ticket=coordinator.Reserve(mode)
                if not ticket then return false end
                admitted=admitted or {key=key,family=family}
                slot.started=true
                return true
            end
            local function register(identity,factory)
                if not owns() or not slot.started or not slot.pending or type(identity)~="table" or type(factory)~="table" then return false end
                for _,field in ipairs({"product","family","mode","pairId","hubId","scriptId","targetId","wrapperProtocol","sourceId"}) do
                    if identity[field]~=target[field] then return false end
                end
                for _,method in ipairs({"Probe","Start","CancelPending","Check"}) do
                    if type(factory[method])~="function" then return false end
                end
                local function startOwned(input,control)
                    local taken=false
                    local wrapped=table.clone(control)
                    wrapped.TakeConfig=function()
                        if taken or not control.IsCurrent() then return nil end
                        taken=true
                        local supplied=control.TakeConfig()
                        return supplied~=nil and supplied or retainedConfig
                    end
                    return factory.Start(input,table.freeze(wrapped))
                end
                local artifact=coordinator.Register(identity,ticket,startOwned)
                if not artifact then return false end
                slot.factory=factory slot.artifact=artifact slot.pending=false
                return true
            end
            diagnostic("protected-entry")
            local prepared,prepareResult,prepareWhy=pcall(options.prepare,target,key,subject,register,owns,admitStart)
            if not slot.started then
                diagnostic("protected-entry","provider-not-started")
                if slots[mode]==slot then slots[mode]=nil end
                if not owns() then return result(false,"cancelled") end
                phase=running and running.phase=="ready" and "running" or "key-entry"
                return result(false,"provider-not-started")
            end
            if not owns() then return result(false,"cancelled") end
             
             
            if prepared and prepareResult==false and prepareWhy=="provider-ended" and slot.pending then
                diagnostic("protected-entry","provider-ended")
                if coordinator and ticket then coordinator.Release(mode,ticket) end
                if slots[mode]==slot then slots[mode]=nil end
                phase=running and running.phase=="ready" and "running" or "key-entry"
                return result(false,"provider-start-failed")
            end
            if not prepared or prepareResult==false or slot.pending then
                diagnostic("protected-entry","provider-start-uncertain")
                slot.pending=true phase="blocked" return result(false,"provider-start-uncertain")
            end
        end
        local slot=slots[mode]
        if running and running.phase=="ready" then
             
            local probed,verdict=pcall(slot.factory.Probe,key,owns)
            if not owns() then return result(false,"cancelled") end
            if not probed or type(verdict)~="table" or verdict.decision~="allow" then
                if probed and type(verdict)=="table" and verdict.decision=="deny" then
                    lastPolicy="deny"
                    local cleaned=stop(false)
                    if cleaned then phase="denied" end
                else phase="running" end
                return result(false,"access-not-confirmed")
            end
        end
        diagnostic("gameplay-activation")
        report("starting")
        if not owns() then return result(false,"cancelled") end
        local ok,reason
        if running and running.phase=="ready" then ok,reason=coordinator.Switch(mode,key)
        else ok,reason=slot.artifact.Activate(key) end
        diagnostic("gameplay-activation",reason)
        if not ok and type(slot.factory.AdmissionDiagnostic)=="function" then
            local read,admission=pcall(slot.factory.AdmissionDiagnostic)
            if read and type(admission)=="table" and table.find({"allow","deny","unavailable","cancelled"},admission.decision) then
                startupDecision=admission.decision
                if admission.decision~="allow" then diagnostic("protected-admission",admission.code) end
            end
        end
        if not owns() then return result(false,"cancelled") end
        local state=coordinator.Snapshot()
        if state.phase=="ready" then phase="running" currentMode=mode lastPolicy="allow" retainedConfig=nil
            if type(options.onStarted)=="function" then pcall(options.onStarted,family,key,subject) end
        elseif not ok and state.phase=="blocked" then
             
            local cleaned=coordinator.Cancel()
            phase=cleaned and "key-entry" or "blocked"
        else phase="starting" currentMode=mode end
        return result(ok,reason)
    end
    stop=function(clear)
        if not inContext() then return result(false,"context-changed") end
        local captured
        if clear and coordinator then
            local active=coordinator.Snapshot()
            if active.phase=="ready" then
                local slot=slots[active.currentMode]
                if not slot or not slot.factory or type(slot.factory.Capture)~="function" then return result(false,"config-unavailable") end
                local ok,value=pcall(slot.factory.Capture)
                if not ok or type(value)~="string" or #value<1 then return result(false,"config-unavailable") end
                captured=value
            end
        end
        if clear then local ok,value=pcall(options.clear) if not ok or value~=true then return result(false,"clear-failed") end end
        if captured then retainedConfig=captured end
        revision+=1
        local cancelled=pcall(cancelLocal)
        local state=coordinator and coordinator.Snapshot()
        if state and state.phase~="idle" then
            local ok,reason=coordinator.Cancel()
            if not ok then phase="blocked" return result(false,reason) end
        end
        if not cancelled then phase="blocked" return result(false,"cleanup-unverified") end
        currentMode=nil
        if phase~="rejoin-saved" and phase~="rejoin-save-failed" then phase="key-entry" end
        return result(true,"stopped-local-runtime")
    end
    facade=table.freeze({Submit=submit,Reset=function() return stop(true) end,Stop=function() return stop(false) end,
        DenyCurrent=function()
            if not inContext() then return false end
            local clean=stop(false) lastPolicy="deny"
            if clean then phase="denied" end
            return clean
        end,
        ObservePolicy=function(decision)
            if not inContext() or not table.find({"allow","deny","unavailable","cancelled"},decision) then return false end
            lastPolicy=decision return true
        end,
        ValidateKey=function(key,externalOwner)
            if not inContext() or type(externalOwner)~="function" then return false,"context-changed" end
            refresh()
            local family=familyOf(key)
            if not family then return false,"invalid-input" end
            if phase=="working" or phase=="starting" or phase=="blocked" then return false,"operation-pending" end
            local running=coordinator and coordinator.Snapshot()
            if admitted and (key~=admitted.key or family~=admitted.family) then
                if running and running.phase~="idle" then return false,"reset-required" end
                local saved,value=pcall(options.save,key)
                phase=saved and value==true and "rejoin-saved" or "rejoin-save-failed"
                return false,phase=="rejoin-saved" and "rejoin-to-validate" or "save-failed-rejoin-required"
            end
            if phase=="rejoin-saved" or phase=="rejoin-save-failed" then return false,"rejoin-required" end
            if running and running.phase~="idle" then return false,"reset-required" end
            if type(options.validateKey)~="function" then return false,"validation-unavailable" end
            revision+=1 local expected=revision
            phase="working"
            local function owns()
                local ok,value=pcall(externalOwner)
                return expected==revision and inContext() and phase=="working" and ok and value==true
            end
            local ok,verdict=pcall(options.validateKey,key,family,subject,owns)
            local owned=owns()
            if expected==revision then phase="key-entry" end
            if not owned then return false,"cancelled" end
            if not ok or type(verdict)~="table" then return false,"validation-unavailable" end
            if verdict.decision=="validated" then return true,"validated" end
            if verdict.decision=="deny" then
                local known=table.find({"account-banned","key-invalid","key-expired","wrong-device","whitelist-required"},verdict.code)
                return false,known and verdict.code or "access-not-confirmed"
            end
            return false,"validation-unavailable"
        end,
        Focus=function()
            refresh()
            if not inContext() or phase~="running" or not coordinator or not currentMode then return false end
            local artifact=coordinator.Get(currentMode)
            if not artifact or type(artifact.Focus)~="function" then return false end
            artifact.Focus() return true
        end,
        Switch=function(mode,progress)
            refresh()
            if not admitted or phase~="running" then return result(false,"not-running") end
            return submit(admitted.key,mode,progress)
        end,
        CheckCurrent=function(externalOwner)
            refresh()
            if not inContext() or phase~="running" or not currentMode then return "inactive" end
            local expected=revision local slot=slots[currentMode]
            local function owner()
                if not inContext() or phase~="running" or revision~=expected then return false end
                if externalOwner==nil then return true end
                if type(externalOwner)~="function" then return false end
                local ok,value=pcall(externalOwner) return ok and value==true
            end
            if not owner() then return "cancelled" end
            local ok,verdict=pcall(slot.factory.Check,admitted.key,owner)
            if not owner() then return "cancelled" end
            if not ok or type(verdict)~="table" then verdict={decision="unavailable"} end
            lastPolicy=(verdict.decision=="allow" or verdict.decision=="deny" or verdict.decision=="cancelled") and verdict.decision or "unavailable"
            if lastPolicy=="deny" then local cleaned=stop(false) if cleaned then phase="denied" end end
             
            return lastPolicy
        end,
        Snapshot=function()
            refresh()
            local prepared={} for mode,slot in pairs(slots) do prepared[mode]=slot.pending and "pending" or "registered" end
            local cleanupDiagnostic
            if phase=="blocked" and currentMode then
                local factory=slots[currentMode] and slots[currentMode].factory
                if factory and type(factory.CleanupDiagnostic)=="function" then
                    local ok,value=pcall(factory.CleanupDiagnostic)
                    if ok and type(value)=="table" then cleanupDiagnostic=value end
                end
            end
            return {phase=phase,jobMatches=inContext(),admittedFamily=admitted and admitted.family or nil,
                cleanupDiagnostic=cleanupDiagnostic,
                currentMode=currentMode,slots=prepared,lastPolicy=lastPolicy,coordinator=coordinator and coordinator.Snapshot() or nil,
                hasRetainedConfig=retainedConfig~=nil,startupStage=startupStage,startupCode=startupCode,startupDecision=startupDecision,
                entryOwnsPeriodicScheduler=false,activePolicyOutage="retry-active",normalPolicyIntervalSeconds=300,productionReady=false}
        end})
    options.environment.__CokeboysRuntimeIntegrationV1=facade
    return facade
end
return create

end)()
local __CB_STORAGE=(function()
 
local FILE="cokeboys_tester_experimental_key.txt"
 
 
local START_FILE="cokeboys_start_pending.txt"
local function normalize(value)
    if type(value)~="string" then return nil end
    value=value:match("^%s*(.-)%s*$")
    if #value>=24 and #value<=128 and value:match("^[a-f0-9]+$") then return value end
    if #value<=128 and value:match("^COKEBOYS%-[A-Z0-9_-]+$") then return value end
    return nil
end
local function create(io)
    io=table.freeze(table.clone(io))
    local loaded,cached=false,nil
    local function accepted(fn,...)
        if type(fn)~="function" then return false end
        local ok,value=pcall(fn,...) return ok and value~=false
    end
    return table.freeze({
        Read=function()
            if loaded then return cached end
            loaded=true
            if type(io.read)~="function" then return nil end
            local ok,value=pcall(io.read,FILE)
            cached=ok and normalize(value) or nil return cached
        end,
        Save=function(value)
            local key=normalize(value)
            if not key or not accepted(io.write,FILE,key) then return false end
            cached=key loaded=true return true
        end,
        MarkStart=function() return accepted(io.write,START_FILE,"1") end,
        ClearStart=function()
            if accepted(io.remove,START_FILE) then return true end
            return accepted(io.write,START_FILE,"")
        end,
        StartPending=function()
            if type(io.read)~="function" then return false end
            local ok,value=pcall(io.read,START_FILE)
            return ok and value=="1"
        end,
        Clear=function()
            local cleared=false
            if type(io.exists)=="function" then
                local ok,present=pcall(io.exists,FILE)
                if ok and present==false then cleared=true end
            end
            if not cleared then cleared=accepted(io.remove,FILE) end
            if not cleared then cleared=accepted(io.write,FILE,"") end
             
            if not cleared and io.read==nil and io.write==nil and io.remove==nil and io.exists==nil then
                cached=nil loaded=true return true,"session-only"
            end
            if not cleared then return false,"clear-failed" end
            cached=nil loaded=true return true,"cleared"
        end,
    })
end
return table.freeze({Create=create,Normalize=normalize})

end)()
local __CB_FLOW=(function()
 
local normalize=__CB_STORAGE.Normalize
local function create(options)
    options=table.freeze(table.clone(options))
    assert(type(options.entry)=="table" and type(options.storage)=="table" and type(options.spawn)=="function"
        and type(options.render)=="function" and type(options.setInput)=="function","Incomplete key presentation")
    local entry,storage=options.entry,options.storage
    local phase,message,revision="key-entry","enter-key",0
    local candidate,mode=nil,nil
    local persisted=false
    local viewAvailable=true
    local submitFinished=false
    local resumePhase=nil
    local lastStartupReason=nil
    local manualClose=false
    local closedInput=nil
     
    local quiet=false
    local function busy() return phase=="validating" or phase=="starting" or phase=="resetting" or phase=="blocked" or phase=="rejoin-required" or phase=="closed" end
     
     
     
    local TRANSIENT={["validation-unavailable"]=true,["precheck-unavailable"]=true,["config-unavailable"]=true,["provider-not-started"]=true}
     
    local function serverHiccup()
        if type(options.connectionFailed)~="function" then return false end
        local ok,failed=pcall(options.connectionFailed) return ok and failed==true
    end
    local function transient(ok,reason) return (not ok or reason==nil or TRANSIENT[reason]==true) and serverHiccup() end
    local function freshAttempt() if type(options.connectionReset)=="function" then pcall(options.connectionReset) end end
     
    local retryHandle=nil
    local function cancelRetry()
        if retryHandle~=nil and type(options.cancel)=="function" then pcall(options.cancel,retryHandle) end
        retryHandle=nil
    end
    local function later(fn)
        if type(options.delay)~="function" then return false end
        cancelRetry()
        local ok,handle=pcall(options.delay,1.5,function() retryHandle=nil fn() end)
        if ok and handle~=nil then retryHandle=handle return true end
        return false
    end
    local function snapshot()
        return table.freeze({phase=phase,message=message,mode=mode,keyPresent=candidate~=nil,persisted=persisted,
            busy=busy(),quiet=quiet and (phase=="validating" or phase=="starting"),viewAvailable=viewAvailable,lastStartupReason=lastStartupReason,productionReady=false})
    end
    local function publish()
        local ok=pcall(options.render,snapshot()) viewAvailable=ok
        if not ok and phase~="running" then phase="blocked" message="view-unavailable" end
        if not ok and type(options.onViewError)=="function" then pcall(options.onViewError,"Key screen unavailable") end
        return ok
    end
    local function sync()
        if phase=="validating" then return publish() end
        if phase=="starting" and not submitFinished then return publish() end
        local ok,state=pcall(entry.Snapshot)
        if not ok or type(state)~="table" then phase="blocked" message="state-unavailable" publish() return false end
        if state.phase=="blocked" then phase="blocked" message="cleanup-unverified"
        elseif state.phase=="rejoin-saved" or state.phase=="rejoin-save-failed" then
            phase="rejoin-required" message=state.phase=="rejoin-saved" and "rejoin-saved" or "rejoin-save-failed"
        elseif state.phase=="denied" then phase="key-entry" message="account-banned"
        elseif phase=="starting" and state.phase=="running" then
            phase="running" mode=state.currentMode
             
             
            pcall(function() if type(storage.ClearStart)=="function" then storage.ClearStart() end end)
            local saved,value=pcall(storage.Save,candidate)
            persisted=saved and value==true message=persisted and "running" or "running-unsaved"
        elseif phase=="starting" and state.phase=="key-entry" then phase="key-entry" message=state.startupDecision=="deny" and state.startupCode=="policy" and "account-banned" or "validation-unavailable"
        elseif (phase=="running" or phase=="reset-confirm") and state.phase=="key-entry" then phase="closed" message="stopped" end
        publish() return true
    end
    local facade
    facade=table.freeze({
        Open=function()
            if phase=="closed" then
                local ok,state=pcall(entry.Snapshot)
                if not ok or state.phase~="key-entry" or state.jobMatches~=true then return false end
                phase="key-entry" mode=nil persisted=false
                if manualClose then
                     
                    local read,saved=pcall(storage.Read)
                    saved=read and normalize(saved) or nil
                    manualClose=false candidate=nil message="enter-key"
                    if not saved or options.autoResume~=true then
                        pcall(options.setInput,closedInput or "") closedInput=nil
                        return publish()
                    end
                    closedInput=nil
                end
                manualClose=false candidate=nil
            end
            if phase~="key-entry" or candidate then publish() return false end
            local ok,value=pcall(storage.Read)
            candidate=ok and normalize(value) or nil
            pcall(options.setInput,candidate or "")
             
             
            local pendingOk,pending=pcall(function() return type(storage.StartPending)=="function" and storage.StartPending()==true end)
            if pendingOk and pending then
                pcall(function() storage.ClearStart() end)
                if candidate then message="last-start-unfinished" end
                return publish()
            end
            if candidate and options.autoResume==true then return facade.Enter(candidate,true) end
            return publish()
        end,
        Enter=function(value,savedStart)
            if phase~="key-entry" and phase~="choose-mode" then return false,"entry-unavailable" end
            local key=normalize(value)
            quiet=savedStart==true
            if not key then quiet=false message="invalid-input" publish() return false,"invalid-input" end
            candidate=key persisted=false phase="validating" message="validating"
            revision+=1 local attempt=revision
            if not publish() then return false,"view-unavailable" end
            local function validate(retry)
                local function owns() return revision==attempt and phase=="validating" end
                if not owns() then return end
                local ok,accepted,reason=pcall(entry.ValidateKey,key,owns)
                if not owns() then return end
                if (not ok or accepted~=true) and not retry and transient(ok,reason) and later(function() freshAttempt() validate(true) end) then return end
                if not ok or accepted~=true then
                    phase="key-entry" quiet=false
                    local known=table.find({"access-not-confirmed","reset-required","account-banned","key-invalid","key-expired","wrong-device","whitelist-required"},reason)
                    message=known and reason or "validation-unavailable"
                    if reason=="rejoin-to-validate" or reason=="save-failed-rejoin-required" or reason=="rejoin-required" then sync() else publish() end
                    return
                end
                phase="choose-mode" message="choose-mode"
                 
                if type(options.readPreferredMode)=="function" then
                    local read,preferred=pcall(options.readPreferredMode)
                    if read and (preferred=="full" or preferred=="lite") then facade.Launch(preferred) return end
                end
                quiet=false
                publish()
            end
            local scheduled,handle=pcall(options.spawn,function() validate(false) end)
            if not scheduled or handle==false then phase="key-entry" message="validation-unavailable" publish() return false,"validation-unavailable" end
            return true
        end,
        Launch=function(selected)
            if phase~="choose-mode" or not candidate or (selected~="full" and selected~="lite") then return false,"selection-unavailable" end
            revision+=1 local attempt=revision local key=candidate
            submitFinished=false
            lastStartupReason=nil
            mode=selected phase="starting" message="starting"
            if type(options.rememberMode)=="function" then pcall(options.rememberMode,selected) end
            if not publish() then return false,"view-unavailable" end
            local function submit(retry)
                if revision~=attempt or phase~="starting" then return end
                pcall(function() if type(storage.MarkStart)=="function" then storage.MarkStart() end end)
                local ok,started,reason=pcall(entry.Submit,key,selected)
                if revision~=attempt then return end
                 
                if ok and not started and not retry and reason~=nil and (TRANSIENT[reason]==true and serverHiccup() or reason=="provider-start-failed") then
                    local read,state=pcall(entry.Snapshot)
                    if not (read and state.phase=="running") and later(function() freshAttempt() submit(true) end) then return end
                end
                submitFinished=true
                 
                lastStartupReason=ok and type(reason)=="string" and #reason<=64 and reason:match("^[a-z][a-z%-]+$") and reason or (not ok and "submit-exception" or nil)
                if not ok then phase="blocked" message="startup-uncertain" publish() return end
                if not started and reason~="already-active" then
                    local read,state=pcall(entry.Snapshot)
                    if read and state.phase=="running" then
                        phase="key-entry" message=reason=="reset-required" and "reset-required" or "validation-unavailable"
                        publish() return
                    end
                end
                sync()
                if not started and phase=="starting" then phase="key-entry" message="validation-unavailable" end
                if reason=="provider-not-started" and phase=="key-entry" then message="start-unavailable" end
                if reason=="provider-start-failed" and phase=="key-entry" then message="start-failed" end
                if reason=="rejoin-to-validate" or reason=="save-failed-rejoin-required" then sync() end
                publish()
            end
            local scheduled,handle=pcall(options.spawn,function() submit(false) end)
            if not scheduled or handle==false then phase="blocked" message="startup-uncertain" publish() return false,"startup-uncertain" end
            return true
        end,
        Refresh=function()
            if phase=="closed" then return false end
            return sync()
        end,
        ReportBusy=function(on)
            if phase~="starting" then return false end
            if on then if message=="login-busy" then return true end message="login-busy"
            elseif message=="login-busy" then message="starting" else return true end
            return publish()
        end,
        ReportSlowStart=function()
            if phase~="starting" then return false end
            message="starting-slow" return publish()
        end,
        Edit=function()
            if phase~="choose-mode" then return false end
            phase="key-entry" message="enter-key" publish() return true
        end,
        RequestReset=function(alreadyConfirmed)
            sync()
            if phase~="running" then return false,"reset-unavailable" end
            resumePhase=phase phase="reset-confirm" message="confirm-reset"
            if alreadyConfirmed==true then return facade.ConfirmReset() end
            publish()
            return true
        end,
        CancelReset=function()
            if phase~="reset-confirm" then return false end
            phase=resumePhase or "running" message=persisted and "running" or "running-unsaved" resumePhase=nil publish() return true
        end,
        ConfirmReset=function()
            if phase~="reset-confirm" then return false,"confirmation-required" end
            revision+=1
            phase="resetting" message="resetting" publish()
            local ok,done,reason=pcall(entry.Reset)
            if not ok or done~=true then
                local read,state=pcall(entry.Snapshot)
                phase=read and state.phase=="running" and "running" or "blocked"
                message=reason=="clear-failed" and "clear-failed" or reason=="config-unavailable" and "config-unavailable" or "cleanup-unverified"
                publish() return false,message
            end
            candidate=nil mode=nil persisted=false resumePhase=nil phase="key-entry" message="enter-key"
            pcall(options.setInput,"") publish() return true
        end,
        Close=function(input)
            if phase=="starting" or phase=="running" or phase=="reset-confirm" or phase=="blocked" then return false,"close-unavailable" end
            closedInput=type(input)=="string" and #input<=128 and input or candidate or ""
            cancelRetry() manualClose=true phase="closed" revision+=1 publish() return true
        end,
         
        CancelRetry=function() cancelRetry() return true end,
        Snapshot=snapshot,
    })
    return facade
end
return create

end)()
local __CB_PRESENTATION=(function()
 
local function create(options)
local Instance,Color3,UDim2,UDim,Vector2,Enum=options.Instance,options.Color3,options.UDim2,options.UDim,options.Vector2,options.Enum
local KEY_PAGE_BACKGROUND_ASSET="rbxassetid://88742259971314"
local function styleCorner(parent,radius)
    local corner=Instance.new("UICorner")
    corner.CornerRadius=UDim.new(0,radius or 8)
    corner.Parent=parent
end
local function styleStroke(parent,color)
    local stroke=Instance.new("UIStroke")
    stroke.Color=color or Color3.fromRGB(65,65,73)
    stroke.Thickness=1
    stroke.Parent=parent
    return stroke
end
local function label(parent,text,size,bold)
    local object=Instance.new("TextLabel")
    object.BackgroundTransparency=1
    object.Font=bold and Enum.Font.GothamBold or Enum.Font.Gotham
    object.Text=text
    object.TextColor3=Color3.fromRGB(242,242,247)
    object.TextSize=size
    object.TextXAlignment=Enum.TextXAlignment.Left
    object.Parent=parent
    return object
end
local function button(parent,text,color)
    local object=Instance.new("TextButton")
    object.AutoButtonColor=true
    object.BackgroundColor3=color
    object.Font=Enum.Font.GothamBold
    object.Text=text
    object.TextColor3=Color3.fromRGB(245,245,249)
    object.TextSize=13
    object.Parent=parent
    return object
end


local gui=Instance.new("ScreenGui") gui.Name="CokeboysKeySystem" gui.ResetOnSpawn=false gui.IgnoreGuiInset=true gui.DisplayOrder=1010 gui.ZIndexBehavior=Enum.ZIndexBehavior.Sibling gui.Parent=options.parent
    local background=Instance.new("ImageLabel")
    background.Name="AuthenticationBackgroundImage"
    background.Size=UDim2.fromScale(1,1)
    background.Position=UDim2.fromScale(0,0)
    background.BackgroundTransparency=1
    background.BorderSizePixel=0
    background.Image=KEY_PAGE_BACKGROUND_ASSET
    background.ImageColor3=Color3.fromRGB(190,190,190)
    background.ImageTransparency=0.28
    background.ScaleType=Enum.ScaleType.Crop
    background.ZIndex=0
    background.Parent=gui
    local backdrop=Instance.new("Frame")
    backdrop.Name="Backdrop"
    backdrop.Size=UDim2.fromScale(1,1)
    backdrop.BackgroundColor3=Color3.fromRGB(4,4,7)
    backdrop.BackgroundTransparency=0.52
    backdrop.BorderSizePixel=0
    backdrop.ZIndex=1
    backdrop.Parent=gui
    local root=Instance.new("Frame")
    root.Name="KeyPageLayout"
    root.AnchorPoint=Vector2.new(0.5,0.5)
    root.Position=UDim2.fromScale(0.5,0.5)
    root.Size=UDim2.fromOffset(470,365)
    root.BackgroundTransparency=1
    root.BorderSizePixel=0
    root.ZIndex=2
    root.Parent=gui
    local scale=Instance.new("UIScale")
    scale.Parent=root
    local card=Instance.new("Frame")
    card.Name="AuthenticationCard"
    card.Size=UDim2.fromScale(1,1)
    card.BackgroundColor3=Color3.fromRGB(9,9,11)
    card.BackgroundTransparency=0.06
    card.BorderSizePixel=0
    card.ClipsDescendants=true
    card.Parent=root
    styleCorner(card,8)
    local cardStroke=styleStroke(card,Color3.fromRGB(55,55,64))
    cardStroke.Name="AuthenticationBorder"
    cardStroke.Thickness=1.25
    cardStroke.Transparency=0.08
    cardStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local outerGlow=styleStroke(card,Color3.fromRGB(78,78,88))
    outerGlow.Name="AuthenticationBorderGlow"
    outerGlow.Thickness=2
    outerGlow.Transparency=0.72
    outerGlow.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local underline=Instance.new("Frame")
    underline.Name="BrandUnderline"
    underline.Size=UDim2.fromOffset(46,3)
    underline.Position=UDim2.fromOffset(76,47)
    underline.BackgroundColor3=Color3.fromRGB(255,210,31)
    underline.BorderSizePixel=0
    underline.Parent=card
    styleCorner(underline,2)
    local logo=Instance.new("Frame")
    logo.Name="CokeboysPikachuLogo"
    logo.Size=UDim2.fromOffset(32,32)
    logo.Position=UDim2.fromOffset(32,13)
    logo.BackgroundColor3=Color3.fromRGB(255,210,31)
    logo.BorderSizePixel=0
    logo.Parent=card
    styleCorner(logo,7)
    local logoImage=Instance.new("ImageLabel")
    logoImage.Size=UDim2.fromScale(1,1)
    logoImage.BackgroundTransparency=1
    logoImage.Image="rbxthumb://type=Asset&id=128335611339738&w=420&h=420"
    logoImage.ScaleType=Enum.ScaleType.Crop
    logoImage.Parent=logo
    for index,x in ipairs({5,23}) do
        local cheek=Instance.new("Frame")
        cheek.Name="CheekAccent"..index
        cheek.Size=UDim2.fromOffset(4,2)
        cheek.Position=UDim2.fromOffset(x,26)
        cheek.BackgroundColor3=Color3.fromRGB(166,55,63)
        cheek.BackgroundTransparency=0.18
        cheek.BorderSizePixel=0
        cheek.ZIndex=3
        cheek.Parent=logo
        styleCorner(cheek,2)
    end
    local brand=label(card,"COKEBOYS",16,true)
    brand.Position=UDim2.fromOffset(76,18);brand.Size=UDim2.fromOffset(190,22)
    local bolt=label(brand,"⚡",15,true)
    bolt.Name="BrandBoltAccent"
    bolt.Position=UDim2.fromOffset(91,0);bolt.Size=UDim2.fromOffset(18,22)
    bolt.TextColor3=Color3.fromRGB(255,210,31)
    local version=label(card,"v2.3",12,true)
    version.Name="VersionBadge"
    version.Position=UDim2.new(1,-116,0,17);version.Size=UDim2.fromOffset(58,24)
    version.BackgroundTransparency=0;version.BackgroundColor3=Color3.fromRGB(20,20,23)
    version.TextColor3=Color3.fromRGB(255,210,31);version.TextXAlignment=Enum.TextXAlignment.Center
    styleCorner(version,12)
    local versionStroke=styleStroke(version,Color3.fromRGB(84,74,30))
    versionStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local close=button(card,"X",Color3.fromRGB(17,17,20))
    close.Name="CloseButton"
    close.Position=UDim2.new(1,-50,0,13);close.Size=UDim2.fromOffset(32,32);close.TextSize=12
    close.AutoButtonColor=false;close.TextColor3=Color3.fromRGB(205,202,212)
    styleCorner(close,4)
    local closeStroke=styleStroke(close,Color3.fromRGB(31,31,35))
    closeStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local title=label(card,"",19,true)
    title.Name="AuthenticationHeading"
    title.Position=UDim2.fromOffset(32,55);title.Size=UDim2.new(1,-64,0,27);title.TextSize=22
    local prompt=label(card,"",13,false)
    prompt.Position=UDim2.fromOffset(32,84);prompt.Size=UDim2.new(1,-64,0,18);prompt.TextSize=12;prompt.TextColor3=Color3.fromRGB(174,172,184)
    local keyLabel=label(card,"",11,false)
    keyLabel.Position=UDim2.fromOffset(32,112);keyLabel.Size=UDim2.new(1,-64,0,16);keyLabel.TextColor3=Color3.fromRGB(194,191,202)

    local input=Instance.new("TextBox")
    input.Name="AccessKey"
    input.Position=UDim2.fromOffset(32,134);input.Size=UDim2.new(1,-64,0,42)
    input.BackgroundColor3=Color3.fromRGB(18,18,22);input.BorderSizePixel=0
    input.ClearTextOnFocus=false;input.Font=Enum.Font.Gotham;input.TextSize=13
    input.TextColor3=Color3.fromRGB(245,243,248);input.PlaceholderColor3=Color3.fromRGB(119,117,129)
    input.PlaceholderText="";input.TextXAlignment=Enum.TextXAlignment.Left
    input.Text=options.input or "";input.Parent=card
    styleCorner(input,6)
    local inputStroke=styleStroke(input,Color3.fromRGB(62,62,70))
    inputStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local padding=Instance.new("UIPadding");padding.PaddingLeft=UDim.new(0,13);padding.PaddingRight=UDim.new(0,13);padding.Parent=input
    local placeholder=label(input,"",13,false)
    placeholder.Name="KeyFormatPlaceholder"
    placeholder.Size=UDim2.new(1,-26,1,0)
    placeholder.Position=UDim2.fromOffset(13,0)
    placeholder.TextColor3=Color3.fromRGB(119,117,129)
    placeholder.Active=false
    placeholder.ZIndex=input.ZIndex+1
    placeholder.Visible=input.Text==""

    local submit=button(card,"",Color3.fromRGB(255,210,31))
    submit.Name="ValidateButton"
    submit.Position=UDim2.fromOffset(32,205);submit.Size=UDim2.new(1,-64,0,40);submit.TextColor3=Color3.fromRGB(20,17,0)
    submit.AutoButtonColor=false
    styleCorner(submit,4)
    local submitStroke=styleStroke(submit,Color3.fromRGB(255,230,109))
    submitStroke.Transparency=0.18
    submitStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local status=label(card,"",12,false)
    status.Name="AuthenticationStatus"
    status.Position=UDim2.fromOffset(32,180);status.Size=UDim2.new(1,-64,0,20);status.TextWrapped=true;status.TextSize=11
    status.AutomaticSize=Enum.AutomaticSize.Y;status.TextYAlignment=Enum.TextYAlignment.Top;status.TextTruncate=Enum.TextTruncate.None
    status.TextColor3=Color3.fromRGB(183,181,191)
    local secondary=Instance.new("Frame")
    secondary.Name="SecondaryActions"
    secondary.Position=UDim2.fromOffset(32,252)
    secondary.Size=UDim2.new(1,-64,0,38)
    secondary.BackgroundTransparency=1
    secondary.Parent=card
    local getKey=button(secondary,"",Color3.fromRGB(238,67,84))
    getKey.Name="GetKeyButton"
    getKey.Size=UDim2.new(0.5,-6,1,0);getKey.TextSize=12;getKey.AutoButtonColor=false
    getKey.TextTruncate=Enum.TextTruncate.AtEnd
    styleCorner(getKey,5)
    local getKeyStroke=styleStroke(getKey,Color3.fromRGB(255,105,119))
    getKeyStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local discord=button(secondary,"",Color3.fromRGB(88,101,242))
    discord.Name="DiscordButton"
    discord.Position=UDim2.new(0.5,6,0,0);discord.Size=UDim2.new(0.5,-6,1,0);discord.TextSize=12
    discord.AutoButtonColor=false;discord.TextColor3=Color3.new(1,1,1);discord.TextTruncate=Enum.TextTruncate.AtEnd
    styleCorner(discord,5)
    local discordStroke=styleStroke(discord,Color3.fromRGB(119,132,255))
    discordStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
     
     
    local notice=Instance.new("Frame")
    notice.Name="AutoExecuteNotice"
    notice.AnchorPoint=Vector2.new(0.5,0.5);notice.Position=UDim2.fromOffset(270,0);notice.Size=UDim2.fromOffset(158,30)
    notice.ZIndex=5;notice.Visible=false
    notice.BackgroundTransparency=0;notice.BackgroundColor3=Color3.fromRGB(242,72,98);notice.BorderSizePixel=0;notice.Parent=root
    styleCorner(notice,15)
    if ColorSequence then  
        local gradient=Instance.new("UIGradient")  
        gradient.Color=ColorSequence.new(Color3.fromRGB(255,92,104),Color3.fromRGB(232,52,122))
        gradient.Parent=notice
    end
    local glow=styleStroke(notice,Color3.fromRGB(255,150,170))
    glow.Thickness=1;glow.Transparency=0.6;glow.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local pill=label(notice,"",10,true)
    pill.Name="Pill"
    pill.Size=UDim2.fromScale(1,1);pill.ZIndex=6;pill.TextColor3=Color3.fromRGB(255,255,255)
    pill.TextXAlignment=Enum.TextXAlignment.Center;pill.TextWrapped=true;pill.TextScaled=true
    local fitText=Instance.new("UITextSizeConstraint");fitText.MaxTextSize=10;fitText.MinTextSize=6;fitText.Parent=pill
    local pillPadding=Instance.new("UIPadding")
    pillPadding.PaddingLeft=UDim.new(0,9);pillPadding.PaddingRight=UDim.new(0,9);pillPadding.PaddingTop=UDim.new(0,3);pillPadding.PaddingBottom=UDim.new(0,3)
    pillPadding.Parent=pill
    local divider=Instance.new("Frame")
    divider.Position=UDim2.fromOffset(32,301);divider.Size=UDim2.new(1,-64,0,1)
    divider.BackgroundColor3=Color3.fromRGB(31,31,35);divider.BorderSizePixel=0;divider.Parent=card
    local language=button(card,"",Color3.fromRGB(18,18,22))
    language.Name="LanguageButton"
    language.Position=UDim2.fromOffset(32,310);language.Size=UDim2.new(1,-64,0,34);language.TextSize=10
    language.AutoButtonColor=false;language.TextColor3=Color3.fromRGB(211,208,219)
    language.TextTruncate=Enum.TextTruncate.AtEnd;language.Font=Enum.Font.GothamMedium
    styleCorner(language,5)
    local languageStroke=styleStroke(language,Color3.fromRGB(62,62,70))
    languageStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border


local blur
if options.lighting then pcall(function() blur=Instance.new("BlurEffect") blur.Name="CokeboysKeyBlur" blur.Size=14 blur.Parent=options.lighting end) end
return {gui=gui,backdrop=backdrop,root=root,card=card,scale=scale,title=title,prompt=prompt,keyLabel=keyLabel,input=input,placeholder=placeholder,submit=submit,status=status,
secondary=secondary,getKey=getKey,discord=discord,notice=notice,noticePill=pill,divider=divider,language=language,close=close,
label=label,button=button,corner=styleCorner,stroke=styleStroke,
setVisible=function(visible) gui.Enabled=visible==true if blur then blur.Enabled=visible==true end end,
destroy=function() if blur then blur:Destroy() blur=nil end gui:Destroy() end}
end
return create

end)()
local __CB_EXPERIENCE_PRESENTATION=(function()
 
local function create(options)
    local Instance,Color3,UDim2,UDim,Vector2,Enum=options.Instance,options.Color3,options.UDim2,options.UDim,options.Vector2,options.Enum
    local gui,Backdrop=options.gui,options.backdrop
    local translateText=options.translate
    local preference={rememberExperience=options.remember==true}
    local connections={}
    local function bind(signal,fn)
        if signal then connections[#connections+1]=signal:Connect(fn) end
    end
        local LayoutRoot=Instance.new("Frame")
        LayoutRoot.Name="ExperiencePageLayout"
        LayoutRoot.AnchorPoint=Vector2.new(0.5,0.5)
        LayoutRoot.Position=UDim2.fromScale(0.5,0.5)
        LayoutRoot.BackgroundTransparency=1
        LayoutRoot.BorderSizePixel=0
        LayoutRoot.Parent=gui
        local LayoutScale=Instance.new("UIScale")
        LayoutScale.Parent=LayoutRoot

        local Frame=Instance.new("Frame")
        Frame.Name="ExperienceSelectorCard"
        Frame.Size=UDim2.fromScale(1,1)
        Frame.BackgroundColor3=Color3.fromRGB(9,9,12)
        Frame.BorderSizePixel=0
        Frame.ClipsDescendants=true
        Frame.Parent=LayoutRoot
        local Corner=Instance.new("UICorner") Corner.CornerRadius=UDim.new(0,8) Corner.Parent=Frame
        local Stroke=Instance.new("UIStroke")
        Stroke.Name="ExperienceSelectorBorder" Stroke.Color=Color3.fromRGB(255,210,31)
        Stroke.Thickness=1.5 Stroke.Transparency=0.16 Stroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border Stroke.Parent=Frame
        local OuterGlow=Instance.new("UIStroke")
        OuterGlow.Name="ExperienceSelectorBorderGlow" OuterGlow.Color=Color3.fromRGB(255,210,31)
        OuterGlow.Thickness=3 OuterGlow.Transparency=0.88 OuterGlow.ApplyStrokeMode=Enum.ApplyStrokeMode.Border OuterGlow.Parent=Frame

        local CloseBtn=Instance.new("TextButton")
        CloseBtn.Name="CloseButton" CloseBtn.Size=UDim2.fromOffset(32,32) CloseBtn.AnchorPoint=Vector2.new(1,0)
        CloseBtn.Position=UDim2.new(1,-18,0,13) CloseBtn.BackgroundColor3=Color3.fromRGB(17,17,20)
        CloseBtn.BorderSizePixel=0 CloseBtn.Text="×" CloseBtn.TextColor3=Color3.fromRGB(180,178,188)
        CloseBtn.AutoButtonColor=false
        CloseBtn.TextSize=20 CloseBtn.Font=Enum.Font.GothamBold CloseBtn.Parent=Frame
        local CloseCorner=Instance.new("UICorner") CloseCorner.CornerRadius=UDim.new(0,4) CloseCorner.Parent=CloseBtn
        local closeStroke=Instance.new("UIStroke") closeStroke.Color=Color3.fromRGB(31,31,35) closeStroke.Parent=CloseBtn

        local Title=Instance.new("TextLabel")
        local PikachuLogoFrame=Instance.new("Frame")
        PikachuLogoFrame.Name="CokeboysPikachuLogo" PikachuLogoFrame.Size=UDim2.fromOffset(32,32) PikachuLogoFrame.Position=UDim2.fromOffset(32,13)
        PikachuLogoFrame.BackgroundColor3=Color3.fromRGB(255,210,31) PikachuLogoFrame.BorderSizePixel=0 PikachuLogoFrame.Parent=Frame
        local logoCorner=Instance.new("UICorner") logoCorner.CornerRadius=UDim.new(0,7) logoCorner.Parent=PikachuLogoFrame
        local PikachuLogo=Instance.new("ImageLabel")
        PikachuLogo.Name="PikachuLogoImage" PikachuLogo.Size=UDim2.fromScale(1,1) PikachuLogo.BackgroundTransparency=1
        PikachuLogo.Image="rbxthumb://type=Asset&id=128335611339738&w=420&h=420" PikachuLogo.ScaleType=Enum.ScaleType.Crop PikachuLogo.Parent=PikachuLogoFrame
        for index,x in ipairs({5,23}) do
            local cheek=Instance.new("Frame") cheek.Name="CheekAccent"..index cheek.Size=UDim2.fromOffset(4,2)
            cheek.Position=UDim2.fromOffset(x,26) cheek.BackgroundColor3=Color3.fromRGB(166,55,63) cheek.BackgroundTransparency=0.18
            cheek.BorderSizePixel=0 cheek.ZIndex=3 cheek.Parent=PikachuLogoFrame
            local cheekCorner=Instance.new("UICorner") cheekCorner.CornerRadius=UDim.new(1,0) cheekCorner.Parent=cheek
        end

        Title.Name="Brand" Title.Size=UDim2.new(1,-128,0,22) Title.Position=UDim2.new(0,76,0,18)
        Title.BackgroundTransparency=1 Title.Text="COKEBOYS" Title.TextColor3=Color3.fromRGB(245,245,245)
        Title.TextSize=16 Title.Font=Enum.Font.GothamBold Title.TextXAlignment=Enum.TextXAlignment.Left Title.Parent=Frame
        local BoltAccent=Instance.new("TextLabel")
        BoltAccent.Name="BrandBoltAccent" BoltAccent.Size=UDim2.fromOffset(18,22) BoltAccent.Position=UDim2.fromOffset(91,0)
        BoltAccent.BackgroundTransparency=1 BoltAccent.Text="⚡" BoltAccent.TextColor3=Color3.fromRGB(255,210,31)
        BoltAccent.TextSize=15 BoltAccent.Font=Enum.Font.GothamBold BoltAccent.TextXAlignment=Enum.TextXAlignment.Left BoltAccent.Parent=Title
        local Heading=Instance.new("TextLabel")
        Heading.Name="SelectorHeading" Heading.Size=UDim2.new(1,-64,0,27) Heading.Position=UDim2.new(0,32,0,51)
        Heading.BackgroundTransparency=1 Heading.TextColor3=Color3.fromRGB(245,245,245) Heading.TextSize=22
        Heading.Font=Enum.Font.GothamBold Heading.TextWrapped=true Heading.TextXAlignment=Enum.TextXAlignment.Left Heading.Parent=Frame
        local Subtitle=Instance.new("TextLabel")
        Subtitle.Name="SelectorSubtitle" Subtitle.Size=UDim2.new(1,-64,0,18) Subtitle.Position=UDim2.new(0,32,0,80)
        Subtitle.BackgroundTransparency=1 Subtitle.TextColor3=Color3.fromRGB(155,155,163) Subtitle.TextSize=13
        Subtitle.Font=Enum.Font.Gotham Subtitle.TextWrapped=true Subtitle.TextXAlignment=Enum.TextXAlignment.Left
        Subtitle.TextYAlignment=Enum.TextYAlignment.Top Subtitle.Parent=Frame

        local function makeExperienceCard(id,recommended)
            local card=Instance.new("TextButton")
            card.Name=id=="lite" and "LiteExperienceCard" or "FullExperienceCard"
            card.Text="" card.AutoButtonColor=false card.BackgroundColor3=Color3.fromRGB(19,19,22) card.BorderSizePixel=0 card.Parent=Frame
            local corner=Instance.new("UICorner") corner.CornerRadius=UDim.new(0,6) corner.Parent=card
            local stroke=Instance.new("UIStroke") stroke.Color=Color3.fromRGB(58,58,66) stroke.Thickness=1 stroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border stroke.Parent=card
            local glow=Instance.new("UIStroke") glow.Color=Color3.fromRGB(255,210,31) glow.Thickness=4 glow.Transparency=1 glow.ApplyStrokeMode=Enum.ApplyStrokeMode.Border glow.Parent=card
            local name=Instance.new("TextLabel")
            name.Name="ExperienceName" name.Size=UDim2.new(1,-74,0,22) name.Position=UDim2.new(0,18,0,20)
            name.BackgroundTransparency=1 name.TextColor3=Color3.fromRGB(245,245,245) name.TextSize=18 name.Font=Enum.Font.GothamBold
            name.TextXAlignment=Enum.TextXAlignment.Left name.Parent=card
            local badge=nil
            if recommended then
                badge=Instance.new("TextLabel") badge.Name="RecommendedBadge" badge.Size=UDim2.fromOffset(98,21)
                badge.Position=UDim2.new(0,18,0,-10) badge.BackgroundColor3=Color3.fromRGB(255,210,31)
                badge.TextColor3=Color3.fromRGB(17,15,5) badge.TextSize=10 badge.Font=Enum.Font.GothamBold badge.Parent=card
                local badgeCorner=Instance.new("UICorner") badgeCorner.CornerRadius=UDim.new(0,3) badgeCorner.Parent=badge
            end
            local tagline=Instance.new("TextLabel")
            tagline.Name="ExperienceTagline" tagline.Size=UDim2.new(1,-36,0,18) tagline.Position=UDim2.new(0,18,0,44)
            tagline.BackgroundTransparency=1 tagline.TextColor3=Color3.fromRGB(155,155,163)
            tagline.TextSize=12 tagline.Font=Enum.Font.Gotham tagline.TextWrapped=true tagline.TextXAlignment=Enum.TextXAlignment.Left
            tagline.TextYAlignment=Enum.TextYAlignment.Top tagline.Parent=card
            local description=Instance.new("TextLabel")
            description.Name="ExperienceDescription" description.Size=UDim2.new(1,-36,0,68) description.Position=UDim2.new(0,18,0,58)
            description.BackgroundTransparency=1 description.TextColor3=Color3.fromRGB(224,224,228) description.TextSize=12.5
            description.Font=Enum.Font.Gotham description.RichText=true description.TextWrapped=true description.TextXAlignment=Enum.TextXAlignment.Left
            description.TextYAlignment=Enum.TextYAlignment.Top description.LineHeight=1.3 description.Parent=card
            local selectedMark=Instance.new("TextLabel")
            selectedMark.Name="SelectionIndicator" selectedMark.Size=UDim2.fromOffset(18,18) selectedMark.AnchorPoint=Vector2.new(1,0)
            selectedMark.Position=UDim2.new(1,-15,0,14) selectedMark.BackgroundColor3=Color3.fromRGB(255,210,31)
            selectedMark.Text="✓" selectedMark.TextColor3=Color3.fromRGB(20,17,0) selectedMark.TextSize=11 selectedMark.Font=Enum.Font.GothamBold
            selectedMark.Visible=false selectedMark.Parent=card
            local selectedCorner=Instance.new("UICorner") selectedCorner.CornerRadius=UDim.new(1,0) selectedCorner.Parent=selectedMark
            return card,name,badge,tagline,description,stroke,glow,selectedMark
        end
        local FullCard,FullName,RecommendedBadge,FullTagline,FullDescription,FullCardStroke,FullGlow,FullSelectedMark=makeExperienceCard("full",true)
        local LiteCard,LiteName,_,LiteTagline,LiteDescription,LiteCardStroke,LiteGlow,LiteSelectedMark=makeExperienceCard("lite",false)

        local rememberExperience=false
        local RememberGroup=Instance.new("Frame")
        RememberGroup.Name="RememberExperienceGroup"
        RememberGroup.AnchorPoint=Vector2.new(0.5,0)
        RememberGroup.Size=UDim2.fromOffset(0,22)
        RememberGroup.AutomaticSize=Enum.AutomaticSize.X
        RememberGroup.BackgroundTransparency=1
        RememberGroup.Parent=Frame
        local RememberLayout=Instance.new("UIListLayout")
        RememberLayout.FillDirection=Enum.FillDirection.Horizontal
        RememberLayout.HorizontalAlignment=Enum.HorizontalAlignment.Center
        RememberLayout.VerticalAlignment=Enum.VerticalAlignment.Center
        RememberLayout.Padding=UDim.new(0,8)
        RememberLayout.Parent=RememberGroup
        local RememberButton=Instance.new("TextButton")
        RememberButton.Name="RememberExperienceToggle" RememberButton.Size=UDim2.fromOffset(15,15)
        RememberButton.BackgroundColor3=Color3.fromRGB(19,18,23) RememberButton.BorderSizePixel=0
        RememberButton.Text="" RememberButton.TextColor3=Color3.fromRGB(20,18,10) RememberButton.TextSize=10
        RememberButton.Font=Enum.Font.GothamBold RememberButton.Parent=RememberGroup
        local rememberCorner=Instance.new("UICorner") rememberCorner.CornerRadius=UDim.new(0,3) rememberCorner.Parent=RememberButton
        local rememberStroke=Instance.new("UIStroke") rememberStroke.Color=Color3.fromRGB(104,87,32) rememberStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border rememberStroke.Parent=RememberButton
        local RememberLabel=Instance.new("TextButton")
        RememberLabel.Name="RememberExperienceLabel" RememberLabel.Size=UDim2.fromOffset(0,22)
        RememberLabel.AutomaticSize=Enum.AutomaticSize.X
        RememberLabel.BackgroundTransparency=1 RememberLabel.TextColor3=Color3.fromRGB(198,195,207)
        RememberLabel.TextSize=12 RememberLabel.Font=Enum.Font.GothamMedium RememberLabel.TextXAlignment=Enum.TextXAlignment.Left
        RememberLabel.AutoButtonColor=false RememberLabel.Parent=RememberGroup

        local Divider=Instance.new("Frame")
        Divider.Name="FooterDivider" Divider.BackgroundColor3=Color3.fromRGB(31,31,35) Divider.BorderSizePixel=0 Divider.Parent=Frame
        local Status=Instance.new("TextLabel")
        Status.Name="SelectorStatus" Status.Size=UDim2.fromOffset(300,20) Status.AnchorPoint=Vector2.new(0.5,0) Status.BackgroundTransparency=1
        Status.Text="" Status.TextColor3=Color3.fromRGB(112,213,151) Status.TextSize=11 Status.Font=Enum.Font.GothamMedium
        Status.TextXAlignment=Enum.TextXAlignment.Center Status.Parent=Frame
        local LoadButton=Instance.new("TextButton")
        LoadButton.Name="LoadSelectedExperienceButton" LoadButton.Size=UDim2.fromOffset(260,38) LoadButton.AnchorPoint=Vector2.new(0.5,0)
        LoadButton.BackgroundColor3=Color3.fromRGB(255,210,31) LoadButton.BorderSizePixel=0 LoadButton.TextColor3=Color3.fromRGB(17,15,5)
        LoadButton.TextSize=12 LoadButton.Font=Enum.Font.GothamBold LoadButton.AutoButtonColor=false LoadButton.Visible=false LoadButton.Active=false LoadButton.Parent=Frame
        local loadCorner=Instance.new("UICorner") loadCorner.CornerRadius=UDim.new(0,4) loadCorner.Parent=LoadButton
        local loadStroke=Instance.new("UIStroke") loadStroke.Color=Color3.fromRGB(255,229,115) loadStroke.Thickness=1 loadStroke.Transparency=1 loadStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border loadStroke.Parent=LoadButton

        local selectedExperience=nil
        local updateSelectorLayout=nil
        local function refreshLoadButtonText()
            if selectedExperience=="full" then
                LoadButton.Text=string.upper(translateText("Launch Full"))
            elseif selectedExperience=="lite" then
                LoadButton.Text=string.upper(translateText("Launch Core"))
            else
                LoadButton.Text=""
            end
        end
        local function refreshFeatureDescriptions(fullSelected,liteSelected)
            local fullBullet="#ffd21f"
            local liteBullet=liteSelected and "#ffd21f" or "#b2b5be"
            local function bullet(color) return string.format("<font color=\"%s\">◆</font>  ",color) end
            FullDescription.Text=bullet(fullBullet)..translateText("All Features")..'\n'..bullet(fullBullet)..translateText("Advanced Controls")..'\n'..bullet(fullBullet)..translateText("Full Customization")..'\n'..bullet(fullBullet)..translateText("Classic Experience")
            LiteDescription.Text=bullet(liteBullet)..translateText("Essential Features")..'\n'..bullet(liteBullet)..translateText("Streamlined Interface")..'\n'..bullet(liteBullet)..translateText("Faster Setup")
        end
        local function setSelectedExperience(experience)
            if experience~="full" and experience~="lite" then experience=nil end
            selectedExperience=experience
            local fullSelected=experience=="full" local liteSelected=experience=="lite"
            FullCardStroke.Color=fullSelected and Color3.fromRGB(255,210,31) or Color3.fromRGB(58,58,66)
            LiteCardStroke.Color=liteSelected and Color3.fromRGB(255,210,31) or Color3.fromRGB(58,58,66)
            FullCardStroke.Thickness=fullSelected and 2 or 1 LiteCardStroke.Thickness=liteSelected and 2 or 1
            FullGlow.Transparency=fullSelected and 0.9 or 1 LiteGlow.Transparency=liteSelected and 0.9 or 1
            FullCard.BackgroundColor3=fullSelected and Color3.fromRGB(29,27,20) or Color3.fromRGB(19,19,22)
            LiteCard.BackgroundColor3=liteSelected and Color3.fromRGB(29,27,20) or Color3.fromRGB(19,19,22)
            FullName.TextColor3=Color3.fromRGB(245,245,245)
            LiteName.TextColor3=Color3.fromRGB(245,245,245)
            FullTagline.TextColor3=fullSelected and Color3.fromRGB(203,193,150) or Color3.fromRGB(162,162,171)
            LiteTagline.TextColor3=liteSelected and Color3.fromRGB(203,193,150) or Color3.fromRGB(172,172,181)
            FullDescription.TextColor3=fullSelected and Color3.fromRGB(240,238,225) or Color3.fromRGB(232,232,235)
            LiteDescription.TextColor3=liteSelected and Color3.fromRGB(240,238,225) or Color3.fromRGB(232,232,235)
            RecommendedBadge.BackgroundColor3=Color3.fromRGB(255,210,31)
            RecommendedBadge.TextColor3=Color3.fromRGB(17,15,5)
            FullSelectedMark.BackgroundColor3=Color3.fromRGB(255,210,31) LiteSelectedMark.BackgroundColor3=Color3.fromRGB(255,210,31)
            FullSelectedMark.TextColor3=Color3.fromRGB(20,17,0) LiteSelectedMark.TextColor3=Color3.fromRGB(20,17,0)
            FullSelectedMark.Visible=fullSelected LiteSelectedMark.Visible=liteSelected
            LoadButton.Visible=experience~=nil LoadButton.Active=experience~=nil
            refreshFeatureDescriptions(fullSelected,liteSelected)
            refreshLoadButtonText()
            if updateSelectorLayout then updateSelectorLayout() end
        end
        local function refreshSelectorLanguage()
            Heading.Text=translateText("Choose Your Experience")
            Subtitle.Text=translateText("Choose how you want Cokeboys to run. You can change this later in Settings.")
            FullName.Text=translateText("Full Experience")
            LiteName.Text=translateText("Core Experience")
            RecommendedBadge.Text=string.upper(translateText("Recommended"))
            FullTagline.Text=translateText("The complete Cokeboys experience.")
            LiteTagline.Text=translateText("A simple, focused Cokeboys experience.")
            refreshFeatureDescriptions(selectedExperience=="full",selectedExperience=="lite")
            RememberLabel.Text=translateText("Remember and skip this screen next time")
            refreshLoadButtonText()
        end
        local function setRemember(value)
            rememberExperience=value==true
            RememberButton.Text=rememberExperience and "✓" or ""
            RememberButton.BackgroundColor3=rememberExperience and Color3.fromRGB(255,210,31) or Color3.fromRGB(19,18,23)
        end
        setRemember(preference and preference.rememberExperience==true or false)
         
         
         
        setSelectedExperience("full")
        refreshSelectorLanguage()

        bind(RememberButton.Activated,function() setRemember(not rememberExperience) end)
        bind(RememberLabel.Activated,function() setRemember(not rememberExperience) end)

        local selectionLocked=false
        local function chooseExperience(experience)
            if selectionLocked or not options.canChoose() then return end
            selectionLocked=true
            FullCard.Active=false LiteCard.Active=false LoadButton.Active=false RememberButton.Active=false RememberLabel.Active=false
            RememberButton.Visible=false RememberLabel.Visible=false
            Status.Text=translateText("Starting %s..."):format(translateText(experience=="lite" and "Core Experience" or "Full Experience"))
            options.launch(experience,rememberExperience)
        end
        bind(FullCard.Activated,function() if not selectionLocked then setSelectedExperience("full") end end)
        bind(LiteCard.Activated,function() if not selectionLocked then setSelectedExperience("lite") end end)
        bind(LoadButton.Activated,function() if selectedExperience then chooseExperience(selectedExperience) end end)
        bind(FullCard.MouseEnter,function() if selectedExperience~="full" then FullCard.BackgroundColor3=Color3.fromRGB(24,24,28) end end)
        bind(FullCard.MouseLeave,function() if selectedExperience~="full" then FullCard.BackgroundColor3=Color3.fromRGB(19,19,22) end end)
        bind(LiteCard.MouseEnter,function() if selectedExperience~="lite" then LiteCard.BackgroundColor3=Color3.fromRGB(25,25,30) end end)
        bind(LiteCard.MouseLeave,function() if selectedExperience~="lite" then LiteCard.BackgroundColor3=Color3.fromRGB(20,20,24) end end)
        bind(LoadButton.MouseEnter,function() if LoadButton.Active then LoadButton.BackgroundColor3=Color3.fromRGB(255,222,75) end end)
        bind(LoadButton.MouseLeave,function() LoadButton.BackgroundColor3=Color3.fromRGB(255,210,31) end)
        bind(CloseBtn.Activated,function()
            options.close()
        end)
        bind(CloseBtn.MouseEnter,function()
            CloseBtn.BackgroundColor3=Color3.fromRGB(190,48,57)
            CloseBtn.TextColor3=Color3.fromRGB(255,255,255)
            closeStroke.Color=Color3.fromRGB(235,81,90)
        end)
        bind(CloseBtn.MouseLeave,function()
            CloseBtn.BackgroundColor3=Color3.fromRGB(17,17,20)
            CloseBtn.TextColor3=Color3.fromRGB(180,178,188)
            closeStroke.Color=Color3.fromRGB(31,31,35)
        end)

        local layoutConnection=nil
        updateSelectorLayout=function()
            if not LayoutRoot.Parent then return end
            local viewport=options.viewport()
            local safeWidth=math.max(1,viewport.X-24) local safeHeight=math.max(1,viewport.Y-24)
            local mobile=type(options.isMobile)=="function" and options.isMobile()==true
            if mobile then
                 
                 
                local portrait=viewport.X<viewport.Y
                local logicalWidth=portrait and 350 or 520
                local logicalHeight=portrait and 410 or 276
                 
                 
                gui.DisplayOrder=1005
                Backdrop.Active=true
                LayoutRoot.AnchorPoint=Vector2.new(0.5,0.5)
                LayoutRoot.Size=UDim2.fromOffset(logicalWidth,logicalHeight)
                local availableHeight=viewport.Y
                if availableHeight<=0 then availableHeight=viewport.Y end
                LayoutScale.Scale=math.min(0.94,safeWidth/logicalWidth,math.max(1,availableHeight-24)/logicalHeight)
                LayoutRoot.Position=UDim2.fromScale(0.5,0.5)
                Heading.TextSize=18; Heading.Position=UDim2.fromOffset(18,45)
                Heading.Size=UDim2.new(1,-36,0,24)
                Subtitle.Position=UDim2.fromOffset(18,69)
                Subtitle.Size=UDim2.new(1,-36,0,portrait and 28 or 18)
                Subtitle.TextSize=10
                PikachuLogoFrame.Position=UDim2.fromOffset(18,10)
                PikachuLogoFrame.Size=UDim2.fromOffset(26,26)
                Title.Position=UDim2.fromOffset(56,12); Title.TextSize=14
                CloseBtn.Position=UDim2.new(1,-12,0,9)
                FullTagline.Visible=false; LiteTagline.Visible=false
                for _,name in ipairs({FullName,LiteName}) do
                    name.TextSize=14; name.Position=UDim2.fromOffset(12,12)
                    name.Size=UDim2.new(1,-46,0,20)
                end
                for _,description in ipairs({FullDescription,LiteDescription}) do
                    description.TextSize=11; description.LineHeight=1.12
                    description.Position=UDim2.fromOffset(12,36)
                    description.Size=UDim2.new(1,-24,0,56)
                end
                RecommendedBadge.TextSize=9; RecommendedBadge.Size=UDim2.fromOffset(88,18)
                RecommendedBadge.Position=UDim2.fromOffset(12,-8)
                local cardWidth=portrait and 314 or 232
                FullCard.Size=UDim2.fromOffset(cardWidth,100)
                LiteCard.Size=UDim2.fromOffset(cardWidth,100)
                FullCard.Position=UDim2.fromOffset(18,portrait and 106 or 96)
                LiteCard.Position=UDim2.fromOffset(portrait and 18 or 270,portrait and 216 or 96)
                local actionY=portrait and 326 or 206
                LoadButton.Size=UDim2.fromOffset(240,40)
                LoadButton.Position=UDim2.new(0.5,0,0,actionY)
                Divider.Visible=false
                RememberLabel.TextSize=10
                RememberGroup.Position=UDim2.new(0.5,0,0,actionY+43)
                Status.Position=RememberGroup.Position
                return
            end
            FullTagline.Visible=true; LiteTagline.Visible=true; Divider.Visible=true
            gui.DisplayOrder=1005; Backdrop.Active=false
            LayoutRoot.AnchorPoint=Vector2.new(0.5,0.5)
            LayoutRoot.Position=UDim2.fromScale(0.5,0.5)
            PikachuLogoFrame.Size=UDim2.fromOffset(32,32); Title.TextSize=16
            CloseBtn.Position=UDim2.new(1,-18,0,13); Subtitle.TextSize=13
            Heading.Size=UDim2.new(1,-64,0,27); RememberLabel.TextSize=12
            LoadButton.Size=UDim2.fromOffset(260,38)
            for _,name in ipairs({FullName,LiteName}) do
                name.TextSize=18; name.Position=UDim2.fromOffset(18,20); name.Size=UDim2.new(1,-74,0,22)
            end
            for _,description in ipairs({FullDescription,LiteDescription}) do
                description.TextSize=12.5; description.LineHeight=1.3
                description.Position=UDim2.fromOffset(18,58); description.Size=UDim2.new(1,-36,0,68)
            end
            RecommendedBadge.TextSize=10; RecommendedBadge.Size=UDim2.fromOffset(98,21)
            RecommendedBadge.Position=UDim2.fromOffset(18,-10)
             
             
            local stacked=safeWidth<520
            local expanded=selectedExperience~=nil
            local logicalWidth=stacked and 350 or 590
            local logicalHeight=stacked and (expanded and 524 or 455) or (expanded and 350 or 310)
            LayoutRoot.Size=UDim2.fromOffset(logicalWidth,logicalHeight)
            LayoutScale.Scale=math.min(1,safeWidth/logicalWidth,safeHeight/logicalHeight)
            if stacked then
                Heading.TextSize=20
                PikachuLogoFrame.Position=UDim2.fromOffset(24,13) Title.Position=UDim2.new(0,68,0,18)
                Heading.Position=UDim2.new(0,24,0,52) Subtitle.Position=UDim2.new(0,24,0,81) Subtitle.Size=UDim2.fromOffset(302,32)
                FullCard.Size=UDim2.fromOffset(302,132) FullCard.Position=UDim2.fromOffset(24,119)
                LiteCard.Size=UDim2.fromOffset(302,132) LiteCard.Position=UDim2.fromOffset(24,266)
                LoadButton.Position=UDim2.new(0.5,0,0,414)
                Divider.Size=UDim2.fromOffset(302,1) Divider.Position=UDim2.fromOffset(24,expanded and 469 or 414)
                RememberGroup.Position=UDim2.new(0.5,0,0,expanded and 486 or 431)
                Status.Position=UDim2.new(0.5,0,0,expanded and 486 or 431)
            else
                Heading.TextSize=22
                PikachuLogoFrame.Position=UDim2.fromOffset(32,13) Title.Position=UDim2.new(0,76,0,18)
                Heading.Position=UDim2.new(0,32,0,52) Subtitle.Position=UDim2.new(0,32,0,81) Subtitle.Size=UDim2.new(1,-64,0,18)
                FullCard.Size=UDim2.fromOffset(260,132) FullCard.Position=UDim2.fromOffset(24,112)
                LiteCard.Size=UDim2.fromOffset(260,132) LiteCard.Position=UDim2.fromOffset(306,112)
                LoadButton.Position=UDim2.new(0.5,0,0,260)
                Divider.Size=UDim2.fromOffset(542,1) Divider.Position=UDim2.fromOffset(24,expanded and 315 or 260)
                RememberGroup.Position=UDim2.new(0.5,0,0,expanded and 328 or 277)
                Status.Position=UDim2.new(0.5,0,0,expanded and 328 or 277)
            end
        end

        if options.resize then bind(options.resize,updateSelectorLayout) end
        updateSelectorLayout()
        return table.freeze({
            Refresh=refreshSelectorLanguage,
            Remember=function() return rememberExperience end,
            SetBusy=function(value,message)
                selectionLocked=value==true
                FullCard.Active=not selectionLocked LiteCard.Active=not selectionLocked
                LoadButton.Active=not selectionLocked RememberButton.Active=not selectionLocked RememberLabel.Active=not selectionLocked
                RememberGroup.Visible=not selectionLocked
                Status.Text=message or ""
            end,
            Destroy=function()
                for _,connection in ipairs(connections) do connection:Disconnect() end
                table.clear(connections) LayoutRoot:Destroy()
            end,
        })
end
return create

end)()
local __CB_VIEW=(function()
 
local TEXT={
    ["enter-key"]="Enter your access key to continue",["choose-mode"]="Choose your experience",
    ["invalid-input"]="Enter a valid Cokeboys or LuaProt key.",["starting"]="Starting Cokeboys...",
    ["validating"]="Validating key...",
    ["starting-slow"]="Still loading the script. On some devices this takes a few minutes, please wait.",
    ["login-busy"]="Lots of people are loading. Trying again…",
    ["validation-unavailable"]="Access could not be verified. Please try again.",
    ["access-not-confirmed"]="Access could not be confirmed.",
    ["account-banned"]="This account is banned from Cokeboys. Contact support if you think this is a mistake.",
    ["key-invalid"]="This key was not found. Check the key or get a new one.",
    ["key-expired"]="This key has expired. Get a new key to continue.",
    ["wrong-device"]="Your device changed (new Roblox install or executor), so this key no longer works here. Get a new key to keep playing.",
    ["whitelist-required"]="This perm key is linked to another account or device. If you reinstalled Roblox or changed executor, use Reset HWID in our Discord.",
    ["rejoin-saved"]="New key saved. Rejoin Roblox to validate and use it.",
    ["rejoin-save-failed"]="The new key could not be saved. Rejoin Roblox and enter it again.",
    ["cleanup-unverified"]="Cokeboys could not confirm the script started. Rejoin Roblox to try again.",
    ["start-failed"]="LuaProt could not start the script. Please try again in a minute.",
    ["start-unavailable"]="The script could not be started. Please try again.",
    ["last-start-unfinished"]="Your last start didn't finish. Press Validate Key to try again, or get a new key if yours expired.",
    ["startup-uncertain"]="Cokeboys is still starting. Wait, or rejoin before trying again.",
    ["state-unavailable"]="Cokeboys could not confirm its current state. Rejoin Roblox to continue.",
    ["clear-failed"]="Could not clear the saved key. Your current session is unchanged.",
    ["config-unavailable"]="Could not preserve your settings. Your current session is unchanged.",
    ["reset-required"]="Reset Key before entering a different key.",
    ["confirm-reset"]="Clear the saved key and stop Cokeboys until you validate a key again? Your configs stay unchanged.",
    ["running-unsaved"]="Your key could not be saved. You may need to enter it again next time.",
}
local createPresentation=__CB_PRESENTATION
local createExperiencePresentation=__CB_EXPERIENCE_PRESENTATION
local function create(options)
    local flow,presentation,lastState,inputValue=nil,nil,nil,""
    local selector=nil
    local preferences=options.preferences
    local connections,remembered,lastNotice,lastBusyPhase={},false,nil,nil
    local languageMenu,confirm,cancel=nil,nil,nil
    local word=function(value)
        if type(options.translate)=="function" then local ok,text=pcall(options.translate,value) if ok and type(text)=="string" and #text>0 then return text end end
        return value
    end
    local function connect(signal,fn) connections[#connections+1]=signal:Connect(fn) end
     
    local PROBLEM={["validation-unavailable"]=true,["access-not-confirmed"]=true,["account-banned"]=true,["key-invalid"]=true,["key-expired"]=true,
        ["wrong-device"]=true,["whitelist-required"]=true,["invalid-input"]=true,["rejoin-save-failed"]=true,["cleanup-unverified"]=true,["start-failed"]=true,["start-unavailable"]=true,
        ["state-unavailable"]=true,["clear-failed"]=true,["config-unavailable"]=true,["running-unsaved"]=true}
    local function statusColor(message)
        local C=options.Color3
        if PROBLEM[message] then return C.fromRGB(255,122,122) end
        return C.fromRGB(255,214,92)
    end
    local function currentLanguage()
        if type(preferences)=="table" and type(preferences.EffectiveLanguage)=="function" then
            local ok,value=pcall(preferences.EffectiveLanguage) if ok and type(value)=="string" then return value end
        end
        return "English"
    end
     
    local function messageText(message)
        if message=="validation-unavailable" and options.diagnostics then
            local ok,text=pcall(options.diagnostics.Describe,currentLanguage())
            if ok and type(text)=="string" then
                if type(options.reportConnection)=="function" then pcall(options.reportConnection) end
                return text
            end
        end
        return word(TEXT[message] or "Cokeboys could not complete that action.")
    end
    local function destroy()
        if options.loadingNotice then options.loadingNotice.Stop() end
        if options.visibility then options.visibility.Stop() end
        if options.notices then options.notices.Stop() end
        if selector then selector.Destroy() selector=nil end
        if presentation then inputValue=presentation.input.Text end
        for _,c in ipairs(connections) do pcall(function() c:Disconnect() end) end table.clear(connections)
        if presentation then pcall(presentation.destroy) end
        presentation=nil languageMenu=nil
    end
    local function readRemembered()
        if type(preferences)=="table" then local ok,_,value=pcall(preferences.ReadMode) remembered=ok and value==true end
    end
    local function refreshCopy()
        local p=presentation if not p then return end
        if options.notices then options.notices.Refresh() end
        p.title.Text=word(lastState and lastState.phase=="choose-mode" and "Choose your experience" or "Access key")
        p.prompt.Text=word("Enter your access key to continue")
        p.keyLabel.Text=word("Access key") p.placeholder.Text=word("Enter your access key")
        p.submit.Text=word("Validate Key") p.getKey.Text=word("Get a Key") p.discord.Text=word("Join Discord")
        p.noticePill.Text=word("NOT RECOMMENDED TO PUT IN AUTO-EXECUTE")
        confirm.Text=word("Reset Key") cancel.Text=word("Cancel")
        if type(preferences)=="table" then
            local ok,choice=pcall(preferences.ReadLanguage)
            local name=ok and preferences.Names[choice] or "English"
            if choice=="Auto" and type(preferences.EffectiveLanguage)=="function" then local done,effective=pcall(preferences.EffectiveLanguage) if done then name=name.." • "..(preferences.Names[effective] or effective) end end
            p.language.Text="🌐  "..name.."   ▼"
        end
        if lastState then
            p.status.Text=lastState.message=="enter-key" and "" or messageText(lastState.message)
             
            local code=lastState.lastStartupReason
            if PROBLEM[lastState.message] and type(code)=="string" then p.status.Text=p.status.Text.."  ("..code..")" end
            p.status.TextColor3=statusColor(lastState.message)
        end
        if selector then selector.Refresh() end
    end
    local function ensure()
        if presentation and presentation.gui.Parent then return end
        destroy() readRemembered()
        local args=table.clone(options) args.input=inputValue
        local p=createPresentation(args) presentation=p
        if options.visibility then options.visibility.Mount(function(hidden)
            if presentation==p then
                p.gui.Enabled=not hidden
                if p.setVisible then p.setVisible(not hidden) end
            end
        end) end
        local U,C,E=options.UDim2,options.Color3,options.Enum
        local function action(text,name,callback,color)
            local b=p.button(p.card,word(text),color or C.fromRGB(255,210,31)) b.Name=name b.TextSize=12 b.TextColor3=C.fromRGB(20,17,0)
            p.corner(b,4) p.stroke(b,C.fromRGB(62,62,70)) connect(b.Activated,function() if flow and not flow.Snapshot().busy then callback() end end) return b
        end
        confirm=action("Reset Key","ConfirmReset",function() flow.ConfirmReset() end)
        cancel=action("Cancel","CancelReset",function() flow.CancelReset() end,C.fromRGB(160,158,170))
        p.input.RichText=false p.input.MultiLine=false p.input.PlaceholderText=""
        p.placeholder.RichText=false
        p.language.Name="LanguagePreference"
        local function fit()
            if not presentation or presentation~=p then return end
            local ok,viewport=pcall(options.viewport) if not ok or not viewport or viewport.X<=0 or viewport.Y<=0 then return end
            local choosing=lastState and lastState.phase=="choose-mode"
            local stacked=viewport.X-24<406
             
            local withInput=p.input.Visible
            local statusTop,statusSize=withInput and 182 or 84,withInput and 14 or 16
            p.status.TextSize=statusSize
            local statusHeight=(p.status.Text=="" and withInput) and 14 or 20
            if options.measureText and lastState and p.status.Text~="" then local measured,size=pcall(options.measureText,p.status.Text,statusSize,p.status.Font,406) if measured and size then statusHeight=math.max(18,math.ceil(size.Y)) end end
            local modeSpace=choosing and 38 or 0
            local actionTop=statusTop+statusHeight+8
            local hasAction=p.submit.Visible or confirm.Visible
            local secondaryTop=(hasAction and actionTop+47 or actionTop+6)+modeSpace
            local secondaryHeight=stacked and 82 or 38
             
            local cleanEntry=lastState and lastState.phase=="key-entry" and not lastState.busy and (lastState.message=="enter-key" or lastState.message==nil or lastState.message=="")
            p.notice.Visible=withInput and not choosing and cleanEntry==true
            local belowButtons=secondaryTop+secondaryHeight
            local dividerTop=belowButtons+(stacked and 13 or 11)
             
            p.divider.Visible=p.language.Visible
            local logicalHeight=p.language.Visible and dividerTop+9+34+21 or belowButtons+28
            p.root.Size=U.fromOffset(470,logicalHeight)
            p.status.Position=U.fromOffset(32,statusTop)
            p.status.Size=U.fromOffset(406,statusHeight)
            p.submit.Position=U.fromOffset(32,actionTop)
            p.secondary.Position=U.fromOffset(32,secondaryTop)
            p.secondary.Size=U.fromOffset(406,stacked and 82 or 38)
            p.getKey.Size=U.fromOffset(stacked and 406 or 197,38)
            p.discord.Size=U.fromOffset(stacked and 406 or 197,38)
            p.discord.Position=U.fromOffset(stacked and 0 or 209,stacked and 44 or 0)
            p.divider.Position=U.fromOffset(32,dividerTop)
            p.language.Position=U.fromOffset(32,dividerTop+9)
            confirm.Position=U.fromOffset(32,actionTop) confirm.Size=U.fromOffset(197,40)
            cancel.Position=U.fromOffset(241,actionTop) cancel.Size=U.fromOffset(197,40)
            p.scale.Scale=math.min(1,math.max(1,viewport.X-24)/470,math.max(1,viewport.Y-24)/logicalHeight)
        end
        p.fit=fit
        connect(p.submit.Activated,function() if flow and not flow.Snapshot().busy then inputValue=p.input.Text flow.Enter(inputValue) end end)
        connect(p.input.FocusLost,function(enterPressed) p.placeholder.Visible=p.input.Text=="" if enterPressed and flow and flow.Snapshot().phase=="key-entry" and not flow.Snapshot().busy then inputValue=p.input.Text flow.Enter(inputValue) end end)
        if p.input.Focused then connect(p.input.Focused,function() p.placeholder.Visible=false end) end
        connect(p.getKey.Activated,function() if flow and not flow.Snapshot().busy then options.openKeyPortal(p.gui,p.getKey) end end)
        connect(p.discord.Activated,function() options.openDiscord(p.gui,p.discord) end)
        connect(p.close.Activated,function() if flow then flow.Close(p.input.Text) end end)
        if options.resize then connect(options.resize,fit) end
        local function hover(button,base,over)
            if button.MouseEnter then connect(button.MouseEnter,function() if not flow or not flow.Snapshot().busy then button.BackgroundColor3=over end end) end
            if button.MouseLeave then connect(button.MouseLeave,function() button.BackgroundColor3=base end) end
        end
        hover(p.submit,C.fromRGB(255,210,31),C.fromRGB(255,230,109))
        hover(p.getKey,C.fromRGB(238,67,84),C.fromRGB(249,82,98))
        hover(p.discord,C.fromRGB(88,101,242),C.fromRGB(108,120,255))
        hover(p.close,C.fromRGB(17,17,20),C.fromRGB(28,28,32))
        hover(p.language,C.fromRGB(18,18,22),C.fromRGB(25,25,30))
        connect(p.language.Activated,function()
            if not flow or flow.Snapshot().busy or type(preferences)~="table" then return end
            if options.closeLinks then options.closeLinks(p.gui) end
            if languageMenu then languageMenu:Destroy() languageMenu=nil return end
            local menu=options.Instance.new("ScrollingFrame") menu.Name="LanguageOptions" menu.Position=U.fromOffset(32,105) menu.Size=U.fromOffset(406,236)
            menu.BackgroundColor3=C.fromRGB(18,18,22) menu.BorderSizePixel=0 menu.ZIndex=50 menu.ScrollBarThickness=4 menu.CanvasSize=U.fromOffset(0,#preferences.Choices*29+8) menu.Parent=p.card
            p.corner(menu,5) p.stroke(menu,C.fromRGB(62,62,70)) languageMenu=menu
            for index,choice in ipairs(preferences.Choices) do
                local b=p.button(menu,preferences.Names[choice],C.fromRGB(25,25,30)) b.Name="Language_"..choice b.Position=U.fromOffset(4,4+(index-1)*29) b.Size=U.fromOffset(394,27) b.ZIndex=51 b.TextSize=12 b.RichText=false p.corner(b,4)
                b.Activated:Connect(function()
                    if presentation~=p or languageMenu~=menu or not menu.Parent or not flow or flow.Snapshot().busy then return end
                    local ok,accepted,durable=pcall(preferences.SaveLanguage,choice) if not ok or not accepted then return end
                    menu:Destroy() languageMenu=nil refreshCopy() fit()
                    if not durable then options.notice(word("Preference changed for this session only.")) end
                end)
            end
        end)
        refreshCopy() fit()
    end
    return table.freeze({
        Bind=function(controller) assert(flow==nil and type(controller)=="table","Key view already bound") flow=controller end,
        RememberMode=function(mode)
            if type(preferences)~="table" then return false end
            if selector then remembered=selector.Remember() end
            if not presentation then readRemembered() end
            local ok,accepted,durable=pcall(preferences.SaveMode,mode,remembered)
            if not ok or not accepted or not durable then pcall(options.notice,word("Preference changed for this session only.")) end
            return ok and accepted==true
        end,
        SetInput=function(value) inputValue=value if presentation then presentation.input.Text=value presentation.placeholder.Visible=value=="" end end,
        Render=function(state)
            lastState=state
            if state.phase=="running" or state.phase=="resetting" or state.phase=="closed" then
                destroy()
                if state.phase=="running" and state.message~="running" and state.message~=lastNotice then lastNotice=state.message pcall(options.notice,word(TEXT[state.message] or "Cokeboys could not complete that action.")) end
                return
            end
             
            if options.diagnostics and (state.phase=="validating" or state.phase=="starting") and lastBusyPhase~=state.phase then pcall(options.diagnostics.Begin) end
            lastBusyPhase=(state.phase=="validating" or state.phase=="starting") and state.phase or nil
            if state.quiet then
                 
                if selector then selector.Destroy() selector=nil end
                if presentation then
                    inputValue=presentation.input.Text
                    for _,c in ipairs(connections) do pcall(function() c:Disconnect() end) end table.clear(connections)
                    pcall(presentation.destroy) presentation=nil languageMenu=nil
                end
                 
                if options.visibility then pcall(options.visibility.Mount,function() end) end
                if options.loadingNotice then options.loadingNotice.Render(state,messageText(state.message)) end
                return
            end
            ensure() local p=presentation local choosing=state.phase=="choose-mode"
            if options.loadingNotice then options.loadingNotice.Render(state,messageText(state.message)) end
            if (state.busy or choosing) and options.closeLinks then options.closeLinks(p.gui) end
            if choosing or (selector and state.phase=="starting") then
                if not selector then
                    local args=table.clone(options)
                    args.gui=p.gui args.backdrop=p.backdrop args.translate=word args.remember=remembered
                    args.canChoose=function() return flow.Snapshot().phase=="choose-mode" and not flow.Snapshot().busy end
                    args.launch=function(selected,remember)
                        remembered=remember==true
                        flow.Launch(selected)
                    end
                    args.close=function() flow.Close() end
                    selector=createExperiencePresentation(args)
                end
                p.root.Visible=false
                selector.SetBusy(state.phase=="starting",state.phase=="starting" and word(TEXT[state.message] or TEXT.starting) or "")
                return
            end
            if selector then selector.Destroy() selector=nil end
            p.root.Visible=true
            p.input.Visible=state.phase=="key-entry" or state.phase=="validating" p.input.TextEditable=state.phase=="key-entry" and not state.busy
            p.keyLabel.Visible=not choosing and p.input.Visible
            p.prompt.Visible=not choosing and p.input.Visible
            p.placeholder.Visible=p.input.Visible and p.input.Text==""
            p.submit.Visible=state.phase=="key-entry" p.submit.Active=not state.busy
            confirm.Visible=state.phase=="reset-confirm" cancel.Visible=confirm.Visible
            p.getKey.Active=not state.busy p.language.Visible=not state.busy and type(preferences)=="table"
            if state.busy and languageMenu then languageMenu:Destroy() languageMenu=nil end
            refreshCopy() p.fit()
        end,
        Destroy=destroy,
    })
end
return create

end)()
local __CB_SCREEN=(function()
 
local createFlow=__CB_FLOW
local createView=__CB_VIEW
local function create(options)
    local task=options.task
    assert(type(task)=="table" and type(task.spawn)=="function" and type(task.delay)=="function" and type(task.cancel)=="function"
        and type(options.isCurrent)=="function","Missing screen ownership")
    local view=createView(options.view)
    local flow,disposed,poll=nil,false,nil
    local startedAt,slow=nil,false
    local uncertain=false
    local function current() local ok,value=pcall(options.isCurrent) return not disposed and ok and value==true end
    local function cancelPoll()
        local record=poll
        if not record then return not uncertain end
        if type(record.thread)~="thread" then uncertain=true return false end
        if record.thread~=coroutine.running() and coroutine.status(record.thread)~="dead" then pcall(task.cancel,record.thread) end
        local clean=record.thread==coroutine.running() or coroutine.status(record.thread)=="dead"
        if clean then poll=nil else uncertain=true end
        return clean and not uncertain
    end
    local function schedule()
        if poll or not current() then return end
        local record={} poll=record
        record.thread=task.delay(slow and 1 or 0.25,function()
            if poll~=record then return end
            poll=nil
            if not current() then disposed=true view.Destroy() return end
            flow.Refresh()
            if flow.Snapshot().phase=="starting" and not slow and startedAt and type(options.clock)=="function" then
                local ok,now=pcall(options.clock)
                if ok and type(now)=="number" and now==now and now>=startedAt and now-startedAt>=options.slowNoticeSeconds then
                    slow=true flow.ReportSlowStart()
                end
            end
        end)
        assert(type(record.thread)=="thread","Screen timer unavailable")
    end
    local diagnostics=type(options.view)=="table" and options.view.diagnostics or nil
    flow=createFlow({entry=options.entry,storage=options.storage,spawn=task.spawn,delay=task.delay,cancel=task.cancel,
        connectionFailed=diagnostics and function() local ok,text=pcall(diagnostics.Describe,"English") return ok and type(text)=="string" end or nil,
        connectionReset=diagnostics and function() pcall(diagnostics.Begin) end or nil,
        readPreferredMode=options.readPreferredMode,autoResume=options.autoResume,rememberMode=view.RememberMode,
        setInput=view.SetInput,onViewError=options.onViewError,
        render=function(state)
            if not current() then view.Destroy() return end
            view.Render(state)
            if state.phase=="starting" then
                if startedAt==nil and type(options.clock)=="function" then
                    assert(type(options.slowNoticeSeconds)=="number" and options.slowNoticeSeconds>0 and options.slowNoticeSeconds<=180,"Invalid startup notice bound")
                    local ok,now=pcall(options.clock)
                    if ok and type(now)=="number" and now==now and now>=0 and now<math.huge then startedAt=now end
                end
                schedule()
            else
                startedAt=nil slow=false
                if not cancelPoll() then error("Screen cleanup unavailable",0) end
            end
        end})
    view.Bind(flow)
    return table.freeze({
        Open=function()
            if not current() then return false end
            if flow.Snapshot().phase=="running" then flow.Refresh() end
            local opened=flow.Open()
            if not opened then view.Render(flow.Snapshot()) end
            return opened
        end,
        RequestReset=function(alreadyConfirmed) if not current() then return false end return flow.RequestReset(alreadyConfirmed) end,
        Refresh=function() if not current() then return false end return flow.Refresh() end,
        ReportBusy=function(on) if not current() then return false end return flow.ReportBusy(on) end,
        Snapshot=function() return flow.Snapshot() end,
        Destroy=function()
            flow.CancelRetry()
            if flow.Snapshot().phase=="validating" then flow.Close() end
            disposed=true local clean=cancelPoll() view.Destroy() return clean
        end,
    })
end
return create

end)()
local __CB_SCOPE=(function()
 
local api=__CB_API
local function create(options)
    local task=table.freeze(table.clone(options.task))
    local records={}
    local function verify()
        local clean=true
        for record in pairs(records) do
            if type(record.thread)=="thread" and coroutine.status(record.thread)=="dead" then records[record]=nil else clean=false end
        end
        return clean
    end
    local function cancelThread(thread)
        if type(thread)~="thread" or thread==coroutine.running() then return false end
        if coroutine.status(thread)~="dead" then pcall(task.cancel,thread) end
        return coroutine.status(thread)=="dead"
    end
    local tracked={wait=task.wait,cancel=cancelThread,spawn=function(fn,...)
        local record={} records[record]=true
        record.thread=task.spawn(fn,...)
        assert(type(record.thread)=="thread","Outer request task unavailable")
        verify() return record.thread
    end}
    local bounded,cancelBounded=api.newBoundedRequest({task=tracked,clock=options.clock})
    return table.freeze({Call=function(...)
        if not verify() then return false,nil,"cleanup-unverified" end
        local ok,value,reason=bounded(...)
        if not verify() then return false,nil,"cleanup-unverified" end
        return ok,value,reason
    end,
        Cancel=function()
            cancelBounded()
            for record in pairs(records) do if cancelThread(record.thread) then records[record]=nil end end
            return verify()
        end,Verify=verify})
end
return create

end)()
local __CB_PROVIDER_NOTICE=(function()
local function bind(options)
    if type(options.progress)~="function" then return function() end end
    local active=true
    local callback=function(step)
        if not active or type(step)~="number" or step~=step or step==math.huge or step==-math.huge then return end
        local ok,current=pcall(options.current)
        if ok and current==true then pcall(options.progress,step) end
    end
    local records={}
    local function release()
        active=false
        for environment,record in pairs(records) do
            pcall(function() if environment.LP_CUSTOM_LOADER==callback then environment.LP_CUSTOM_LOADER=record.previous end end)
        end
    end
    for _,environment in ipairs({options.environment,options.loaderEnvironment}) do
        if not records[environment] then
            records[environment]={previous=environment.LP_CUSTOM_LOADER}
            local ok=pcall(function() environment.LP_CUSTOM_LOADER=callback end)
            if not ok then release() return function() end end
        end
    end
    return release
end
return bind

end)()
local __CB_NATIVE_LOADER=(function()
 
local bindProviderNotice=__CB_PROVIDER_NOTICE
local identityFields={"product","family","mode","pairId","hubId","scriptId","targetId","wrapperProtocol","sourceId"}
local channel="__CokeboysNativeEntryHandoffV1"
local function finite(x) return type(x)=="number" and x==x and x>-math.huge and x<math.huge end
local function equal(a,b)
    if type(a)~="table" or type(b)~="table" then return false end
    for _,field in ipairs(identityFields) do if a[field]~=b[field] then return false end end
    return true
end
 
 
local ENDED_GRACE=60
local function keyValid(key) return type(key)=="string" and #key>=24 and #key<=128 and key:match("^[a-f0-9]+$")~=nil end
local function create(options)
    options=table.freeze(table.clone(options))
    assert(type(options.environment)=="table" and type(options.getJob)=="function" and type(options.targets)=="table"
        and type(options.readLoader)=="function" and type(options.compile)=="function" and type(options.getEnvironment)=="function"
        and type(options.clock)=="function" and type(options.spawn)=="function"
        and type(options.wait)=="function","Missing native loader dependencies")
    local targets={}
    for _,mode in ipairs({"full","lite"}) do
        local t=options.targets[mode]
        assert(type(t)=="table" and t.product=="pvp" and t.family=="native" and t.mode==mode
            and type(t.scriptId)=="string" and #t.scriptId==20 and t.scriptId:match("^%d+$"),"Invalid compiled native target")
        for _,field in ipairs(identityFields) do assert(type(t[field])=="string" and #t[field]>=1 and #t[field]<=128,"Incomplete native target") end
        targets[mode]=table.freeze(table.clone(t))
    end
    local job=tostring(options.getJob())
    local busy,uncertain,pinnedKey,pinnedSerial=false,false,nil,nil
    local function inJob() return tostring(options.getJob())==job end
    return function(target,key,subject,register,owner,admitStart)
        local compiled=type(target)=="table" and targets[target.mode]
        assert(compiled and equal(target,compiled) and keyValid(key) and type(subject)=="table"
            and type(register)=="function" and type(owner)=="function" and type(admitStart)=="function","Invalid native preparation")
        local function current()
            local ok,value=pcall(owner)
            return ok and value==true and inJob()
        end
        if busy or uncertain or not current() or pinnedKey and pinnedKey~=key or rawget(options.environment,channel)~=nil then return false end
        busy=true
        subject=table.freeze(table.clone(subject))
        local started=false
        local handoff,releaseNotice
         
         
         
        local wroteKey,previousKey=false,nil
        local function release()
            if releaseNotice then releaseNotice() releaseNotice=nil end
            if handoff and rawget(options.environment,channel)==handoff then options.environment[channel]=nil end
            if wroteKey and not started and rawget(options.environment,"lp_key")==key then options.environment.lp_key=previousKey end
            busy=false
        end
        local why=nil
        local ok,registered=pcall(function()
             
            local fetched,source=pcall(options.readLoader,"https://luaprot.net/api/v3/loaders/get/"..compiled.scriptId)
            if not current() or not fetched or type(source)~="string" or #source<1 then return false end
            local built,chunk=pcall(options.compile,source) source=nil
            if not current() or not built or type(chunk)~="function" then return false end
            local envOk,loaderEnvironment=pcall(options.getEnvironment,chunk)
            if not current() or not envOk or type(loaderEnvironment)~="table" then return false end
             
            local inputOk=pcall(function()
                loaderEnvironment.lp_key=key
                previousKey=rawget(options.environment,"lp_key") wroteKey=true
                options.environment.lp_key=key
                assert(loaderEnvironment.lp_key==key and options.environment.lp_key==key,"Native input not accepted")
            end)
            if not inputOk or not current() then return false end
            releaseNotice=bindProviderNotice({environment=options.environment,loaderEnvironment=loaderEnvironment,current=current,progress=options.progress})
            local claimed,accepted=false,false
            handoff=table.freeze({Protocol="cb-native-entry-v1",JobId=job,
                Claim=function(identity,actualKey,serial)
                    if claimed or not current() or rawget(options.environment,channel)~=handoff
                        or actualKey~=key or not equal(identity,compiled) or type(serial)~="string" or #serial<1 or #serial>96
                        or not serial:match("^[%w_-]+$") or pinnedSerial and pinnedSerial~=serial then return nil end
                    claimed=true options.environment[channel]=nil
                    return table.freeze({Subject=table.freeze(table.clone(subject)),Register=function(factory)
                        if accepted or not current() then return false end
                        accepted=register(compiled,factory)==true
                        if accepted then pinnedSerial=pinnedSerial or serial end
                        return accepted
                    end})
                end})
            if not current() or not admitStart() then return false end
             
            started=true pinnedKey=key
            options.environment[channel]=handoff
            local ended,failed=false,false
            options.spawn(function()
                if not current() then ended=true failed=true return end
                local ran=pcall(chunk)
                ended=true failed=not ran
            end)
            local began=options.clock()
            if not finite(began) then return false end
            local endedAt=nil
            while current() do
                 
                 
                if failed then if not accepted then why="provider-ended" end return false end
                if accepted then return true end
                local now=options.clock()
                if not finite(now) or now<began then return false end
                if ended and not endedAt then endedAt=now end
                if endedAt and now-endedAt>=ENDED_GRACE then why="provider-ended" return false end
                options.wait(0.05)
            end
            return false
        end)
         
        if started and (not ok or registered~=true) and why~="provider-ended" then uncertain=true end
        release()
         
        return ok and registered==true,why
    end
end
return create

end)()
local __CB_HANDOFF=(function()
 
local fields={"product","family","mode","pairId","hubId","scriptId","targetId","wrapperProtocol","sourceId"}
local channel="__CokeboysCompatibleEntryHandoffV1"
local function create(options)
    options=table.freeze(table.clone(options))
    local identity=table.freeze(table.clone(options.identity))
    local subject=table.freeze(table.clone(options.subject))
    assert(identity.product=="pvp" and identity.family=="compatible" and (identity.mode=="full" or identity.mode=="lite")
        and identity.wrapperProtocol=="cb-pvp-factory-v1" and type(options.key)=="string" and #options.key<=128
        and options.key:match("^COKEBOYS%-[A-Z0-9_-]+$") and type(options.getJob)=="function"
        and type(options.isCurrent)=="function" and type(options.register)=="function" and type(options.environment)=="table",
        "Invalid compatible handoff")
    for _,field in ipairs(fields) do assert(type(identity[field])=="string" and #identity[field]>=1 and #identity[field]<=128,"Incomplete compatible target") end
    assert(identity.scriptId:match("^%d+$") and #identity.scriptId==20 and identity.hubId:match("^%d+$") and #identity.hubId==20,"Invalid compatible provider target")
    assert(type(subject.username)=="string" and #subject.username>=1 and #subject.username<=32 and subject.username:match("^[%w_]+$")
        and type(subject.hwid)=="string" and #subject.hwid>=1 and #subject.hwid<=256 and subject.hwid:match("^[%w_.:%-]+$"),"Invalid compatible subject")
    assert(rawget(options.environment,channel)==nil,"Compatible entry already pending")
    local job=tostring(options.getJob()) local claimed,registered=false,false
    local function current()
        local ok,value=pcall(options.isCurrent)
        return tostring(options.getJob())==job and ok and value==true
    end
    local handoff
    handoff=table.freeze({Protocol="cb-compatible-entry-v1",JobId=job,
        ReadKey=function()
            if claimed or not current() or rawget(options.environment,channel)~=handoff then return nil end
            return options.key
        end,
        Claim=function(actual,key)
            if claimed or not current() or rawget(options.environment,channel)~=handoff or key~=options.key or type(actual)~="table" then return nil end
            for _,field in ipairs(fields) do if actual[field]~=identity[field] then return nil end end
            claimed=true options.environment[channel]=nil
            return table.freeze({Subject=subject,Register=function(factory)
                if registered or not current() then return false end
                local accepted=options.register(identity,factory)==true
                if accepted then registered=true end
                return accepted
            end})
        end})
    options.environment[channel]=handoff
    return table.freeze({Dispose=function() if rawget(options.environment,channel)==handoff then options.environment[channel]=nil end end,
        Registered=function() return registered end})
end
return create

end)()
local __CB_COMPATIBLE_LOADER=(function()
 
local createHandoff=__CB_HANDOFF
local bindProviderNotice=__CB_PROVIDER_NOTICE
local fields={"product","family","mode","pairId","hubId","scriptId","targetId","wrapperProtocol","sourceId"}
local function same(a,b)
    if type(a)~="table" or type(b)~="table" then return false end
    for _,field in ipairs(fields) do if a[field]~=b[field] then return false end end return true
end
 
local ENDED_GRACE=60
local function finite(x) return type(x)=="number" and x==x and x>=0 and x<math.huge end
local function create(options)
    options=table.freeze(table.clone(options))
    for _,field in ipairs({"getJob","readLoader","compile","getEnvironment","clock","spawn","wait"}) do
        assert(type(options[field])=="function","Incomplete compatible loader")
    end
    assert(type(options.environment)=="table" and type(options.resolver)=="table" and type(options.resolver.Resolve)=="function","Invalid compatible loader bounds")
    local targets={}
    for _,mode in ipairs({"full","lite"}) do
        local target=table.freeze(table.clone(options.targets[mode]))
        assert(target.product=="pvp" and target.family=="compatible" and target.mode==mode
            and type(target.scriptId)=="string" and #target.scriptId==20 and target.scriptId:match("^%d+$"),"Invalid compiled compatible target")
        for _,field in ipairs(fields) do assert(type(target[field])=="string" and #target[field]>=1 and #target[field]<=128,"Incomplete compatible target") end
        targets[mode]=target
    end
    local job=tostring(options.getJob()) local busy,uncertain,pinnedKey=false,false,nil
    return function(target,key,subject,register,owner,admitStart)
        local compiled=type(target)=="table" and targets[target.mode]
        assert(compiled and same(compiled,target) and type(key)=="string" and #key<=128 and key:match("^COKEBOYS%-[A-Z0-9_-]+$")
            and type(subject)=="table" and type(register)=="function" and type(owner)=="function" and type(admitStart)=="function","Invalid compatible preparation")
        local function current()
            local ok,value=pcall(owner) return ok and value==true and tostring(options.getJob())==job
        end
        if busy or uncertain or not current() or pinnedKey and pinnedKey~=key
            or rawget(options.environment,"__CokeboysCompatibleEntryHandoffV1")~=nil then return false end
        busy=true local started=false local handoff,releaseNotice
         
        local wroteKey,previousKey,providerKey=false,nil,nil
        local why=nil
        local ok,value=pcall(function()
            local delivery=options.resolver.Resolve(compiled,key,subject,current)
            if not current() or type(delivery)~="table" or delivery.decision~="resolved" or delivery.scriptId~=compiled.scriptId
                or type(delivery.providerKey)~="string" or #delivery.providerKey<24 or #delivery.providerKey>128
                or not delivery.providerKey:match("^[a-f0-9]+$") then return false end
            local fetched,source=pcall(options.readLoader,"https://luaprot.net/api/v3/loaders/get/"..compiled.scriptId)
            if not current() or not fetched or type(source)~="string" or #source<1 then return false end
            local built,chunk=pcall(options.compile,source) source=nil
            if not current() or not built or type(chunk)~="function" then return false end
            local found,environment=pcall(options.getEnvironment,chunk)
            if not current() or not found or type(environment)~="table" then return false end
            providerKey=delivery.providerKey previousKey=rawget(options.environment,"lp_key") wroteKey=true
            environment.lp_key=delivery.providerKey options.environment.lp_key=delivery.providerKey
            if environment.lp_key~=delivery.providerKey or options.environment.lp_key~=delivery.providerKey then return false end
            releaseNotice=bindProviderNotice({environment=options.environment,loaderEnvironment=environment,current=current,progress=options.progress})
            if not current() or not admitStart() then return false end
            started=true pinnedKey=key
            handoff=createHandoff({environment=options.environment,identity=compiled,key=key,subject=subject,
                getJob=options.getJob,isCurrent=current,register=register})
            local ended,failed=false,false
            options.spawn(function()
                if not current() then ended=true failed=true return end
                local ran=pcall(chunk) ended=true failed=not ran
            end)
            local start=options.clock()
            if not finite(start) then return false end
            local endedAt=nil
            while current() do
                 
                 
                if failed then if not handoff.Registered() then why="provider-ended" end return false end
                if handoff.Registered() then return true end
                local now=options.clock()
                if not finite(now) or now<start then return false end
                if ended and not endedAt then endedAt=now end
                if endedAt and now-endedAt>=ENDED_GRACE then why="provider-ended" return false end
                options.wait(0.05)
            end
            return false
        end)
        if started and (not ok or value~=true) and why~="provider-ended" then uncertain=true end
        if handoff then handoff.Dispose() end
        if releaseNotice then releaseNotice() end
        if wroteKey and not started and rawget(options.environment,"lp_key")==providerKey then options.environment.lp_key=previousKey end
        busy=false
         
        return ok and value==true,why
    end
end
return create

end)()
local __CB_RESOLVER=(function()
 
local function create(options)
    options=table.freeze(table.clone(options))
    for _,name in ipairs({"request","encode","decode","clock","wallClock","wait","bounded"}) do
        assert(type(options[name])=="function","Incomplete compatible resolver")
    end
    assert(type(options.url)=="string" and #options.url<=256 and options.url:match("^https://[a-z0-9][a-z0-9%.%-]*/[%w/_%-]+$")
        and type(options.requestSeconds)=="number" and options.requestSeconds>0 and options.requestSeconds<=15
        and type(options.budgetSeconds)=="number" and options.budgetSeconds>=options.requestSeconds and options.budgetSeconds<=75,
        "Invalid compiled compatible resolver")
    assert(options.onBusy==nil or type(options.onBusy)=="function","Invalid busy signal")
    local busy,revision=false,0
    local function finite(x) return type(x)=="number" and x==x and x>=0 and x<math.huge end
    local function result(decision) return {decision=decision} end
    return table.freeze({CancelPending=function() revision+=1 busy=false end,
        Resolve=function(target,key,subject,owner)
            assert(type(target)=="table" and target.family=="compatible" and (target.mode=="full" or target.mode=="lite")
                and type(key)=="string" and key:match("^COKEBOYS%-[A-Z0-9_-]+$") and #key<=128
                and type(subject)=="table" and type(subject.username)=="string" and type(subject.hwid)=="string"
                and type(owner)=="function","Invalid compatible resolution")
            if busy then return result("unavailable") end
            local attempt=revision
            local function current() local ok,value=pcall(owner) return attempt==revision and ok and value==true end
            if not current() then return result("cancelled") end
            local start=options.clock()
            if not finite(start) then return result("unavailable") end
            busy=true
            local signalled=false
            local function signal(on) if options.onBusy and signalled~=on then signalled=on pcall(options.onBusy,on) end end
            local ok,value=pcall(function()
                local body=options.encode({protocol="cb-pvp-start-v1",identity={key=key,username=subject.username,hwid=subject.hwid},
                    mode=target.mode,expectedPair=target.pairId})
                if type(body)~="string" or #body<2 or #body>4096 then return result("unavailable") end
                local ordinary=0
                while current() do
                    local now=options.clock()
                    if not finite(now) or now<start or now-start>=options.budgetSeconds then return result("unavailable") end
                    ordinary+=1
                    local sent,response=options.bounded(options.request,{Url=options.url,Method="POST",
                        Headers={["Content-Type"]="application/json",["Cache-Control"]="no-store"},Body=body},
                        math.min(options.requestSeconds,options.budgetSeconds-(now-start)),current)
                    if not current() then return result("cancelled") end
                    local status=sent and type(response)=="table" and tonumber(response.StatusCode or response.status_code or response.Status or response.status)
                    local raw=sent and type(response)=="table" and (response.Body or response.body)
                    local decoded,data=false,nil
                    if type(raw)=="string" and #raw>=2 and #raw<=32768 then decoded,data=pcall(options.decode,raw) end
                    if decoded and type(data)=="table" and data.success==true then
                        local selection=data.selection
                        if status~=200 or data.protocol~="cb-pvp-start-v1" or type(selection)~="table"
                            or selection.product~=target.product or selection.mode~=target.mode or selection.pairId~=target.pairId
                            or selection.targetId~=target.targetId or selection.wrapperProtocol~=target.wrapperProtocol
                            or data.script_id~=target.scriptId or type(data.provider_key)~="string" or #data.provider_key<24
                            or #data.provider_key>128 or not data.provider_key:match("^[a-f0-9]+$")
                            or type(data.legacy)~="table" or type(data.legacy.permanent)~="boolean" then return result("unavailable") end
                        if not data.legacy.permanent then
                            local wall=options.wallClock() local expires=data.legacy.expires_at
                            if not finite(wall) or not finite(expires) or expires%1~=0 or expires<=wall then return result("denied") end
                        end
                        return {decision="resolved",providerKey=data.provider_key,scriptId=data.script_id}
                    end
                    local busyResponse=decoded and type(data)=="table" and status==503 and data.reason=="login-busy"
                    local seconds
                    if busyResponse then
                        seconds=tonumber(data.retry_after)
                        if not finite(seconds) or seconds<1 or seconds>60 then return result("unavailable") end
                        seconds=math.ceil(seconds) ordinary-=1
                        signal(true)
                    elseif decoded and type(data)=="table" and data.success==false and (status==200 or status==400 or status==403) then
                        return result("denied")
                    elseif ordinary>=3 then return result("unavailable")
                    else seconds=math.min(4,1.25*(2^(ordinary-1))) end
                    now=options.clock()
                    if not finite(now) or now<start or now-start+seconds>=options.budgetSeconds then return result("unavailable") end
                    options.wait(seconds)
                end
                return result("cancelled")
            end)
            signal(false)
            if attempt==revision then busy=false end
            if not current() then return result("cancelled") end
            return ok and value or result("unavailable")
        end})
end
return create

end)()
local __CB_KEY_VALIDATION=(function()
 
 
local function create(options)
    local denialCodes={["Banned"]="account-banned",["Invalid key"]="key-invalid",["Key has expired"]="key-expired",
        ["Key is locked to another user"]="wrong-device",["This key requires whitelist access"]="whitelist-required"}
    assert(type(options.request)=="function" and type(options.bounded)=="function" and type(options.decode)=="function" and type(options.encode)=="function"
        and type(options.compatibleUrl)=="string" and options.compatibleUrl:match("^https://[a-z0-9%.%-]+/validatekey$")
        and type(options.seconds)=="number" and options.seconds>0 and options.seconds<=15
        and type(options.clock)=="function" and type(options.wait)=="function" and type(options.budgetSeconds)=="number"
        and options.budgetSeconds>=options.seconds and options.budgetSeconds<=75,"Invalid key validation binding")
    return function(key,family,subject,owns)
        if not owns() then return {decision="cancelled"} end
        if family=="native" then return {decision="validated"} end
        if family~="compatible" then return {decision="deny"} end
        local encoded,body=pcall(options.encode,{key=key,username=subject.username,hwid=subject.hwid,game="bloxfruits"})
        if not encoded or type(body)~="string" or #body<2 or #body>4096 then return {decision="unavailable"} end
        local started=options.clock()
        if type(started)~="number" or started~=started or started<0 or started==math.huge then return {decision="unavailable"} end
        for attempt=1,3 do
            local now=options.clock()
            if type(now)~="number" or now~=now or now<started or now-started>=options.budgetSeconds then return {decision="unavailable"} end
            local sent,response=options.bounded(options.request,{Url=options.compatibleUrl,Method="POST",Headers={["Cache-Control"]="no-store",["Content-Type"]="application/json"},Body=body},math.min(options.seconds,options.budgetSeconds-(now-started)),owns)
            if not owns() then return {decision="cancelled"} end
            local status=sent and type(response)=="table" and tonumber(response.StatusCode or response.status_code or response.Status or response.status)
            local raw=sent and type(response)=="table" and (response.Body or response.body)
            if status and status>=200 and status<300 and type(raw)=="string" and #raw>=2 and #raw<=65536 then
                local decoded,data=pcall(options.decode,raw)
                if not owns() then return {decision="cancelled"} end
                if decoded and type(data)=="table" and type(data.success)=="boolean" then return {decision=data.success and "validated" or "deny",code=not data.success and denialCodes[data.message] or nil} end
            end
            if attempt<3 then
                local delay=math.min(4,1.25*2^(attempt-1))
                local headers=type(response)=="table" and (response.Headers or response.headers)
                local retryAfter=type(headers)=="table" and tonumber(headers["Retry-After"] or headers["retry-after"])
                if (status==429 or status==503) and retryAfter and retryAfter==retryAfter and retryAfter>=0 then delay=math.max(delay,math.min(retryAfter,60)) end
                now=options.clock()
                if type(now)~="number" or now~=now or now<started or now-started+delay>=options.budgetSeconds then break end
                options.wait(delay)
                if not owns() then return {decision="cancelled"} end
            end
        end
        return {decision="unavailable"}
    end
end
return create

end)()
local __CB_EXECUTOR_COMPAT=(function()
 
local function unsupportedExecutor(environment)
    local detectors={}
    local function add(value) if type(value)=="function" and not table.find(detectors,value) then detectors[#detectors+1]=value end end
    add(getexecutorname)
    add(identifyexecutor)
    if type(environment)=="table" then add(environment.getexecutorname) add(environment.identifyexecutor) end
    for _,detect in ipairs(detectors) do
        local ok,name=pcall(detect)
        if ok and type(name)=="string" and #name<=128 then
            local normalized=name:lower():match("^%s*(.-)%s*$")
            for _,entry in ipairs({{"xeno","Xeno"},{"solara","Solara"}}) do
                local rest=normalized:sub(#entry[1]+1)
                if normalized:sub(1,#entry[1])==entry[1] and (rest=="" or rest:match("^[%s%-%_vV%d%(]")) then return entry[2] end
            end
        end
    end
    return nil
end

local function show(options,name,onClosed)
    local game,workspace,TweenInfo=options.game or game,options.workspace or workspace,options.TweenInfo or TweenInfo
    local Instance,Color3,UDim2,UDim,Vector2,Enum=options.Instance,options.Color3,options.UDim2,options.UDim,options.Vector2,options.Enum
    local Players=game:GetService("Players")
    local owner={} local released=false
    local KEY_PAGE_BACKGROUND_ASSET="rbxassetid://88742259971314"
    local DISCORD_INVITE="https://discord.gg/VfEn7Zywmd"
    local function ownsStartup() return not released end
    local function releaseStartup() if not released then released=true if onClosed then onClosed() end end end
    local function destroyGui() if owner.Gui then local gui=owner.Gui owner.Gui=nil gui:Destroy() end end
    local function copyText(value) local writer=setclipboard or toclipboard return type(writer)=="function" and pcall(writer,value) end
    local function detectLanguage()
        if type(options.preferences)=="table" and type(options.preferences.EffectiveLanguage)=="function" then
            local ok,value=pcall(options.preferences.EffectiveLanguage) if ok then return value end
        end
        return "English"
    end
local function styleCorner(parent,radius)
    local corner=Instance.new("UICorner")
    corner.CornerRadius=UDim.new(0,radius or 8)
    corner.Parent=parent
end
local function styleStroke(parent,color)
    local stroke=Instance.new("UIStroke")
    stroke.Color=color or Color3.fromRGB(65,65,73)
    stroke.Thickness=1
    stroke.Parent=parent
    return stroke
end
local function label(parent,text,size,bold)
    local object=Instance.new("TextLabel")
    object.BackgroundTransparency=1
    object.Font=bold and Enum.Font.GothamBold or Enum.Font.Gotham
    object.Text=text
    object.TextColor3=Color3.fromRGB(242,242,247)
    object.TextSize=size
    object.TextXAlignment=Enum.TextXAlignment.Left
    object.Parent=parent
    return object
end
local function button(parent,text,color)
    local object=Instance.new("TextButton")
    object.AutoButtonColor=true
    object.BackgroundColor3=color
    object.Font=Enum.Font.GothamBold
    object.Text=text
    object.TextColor3=Color3.fromRGB(245,245,249)
    object.TextSize=13
    object.Parent=parent
    return object
end

local function compatibilityWords(language)
    local translations={
        English={heading="%s is not supported",body="This executor cannot run Cokeboys. Please switch to a supported executor.",help="Join our Discord for supported executors and help.",discord="Discord Link",copied="Discord link copied. Paste it into your browser."},
        Spanish={heading="%s no es compatible",body="Este ejecutor no puede ejecutar Cokeboys. Usa un ejecutor compatible.",help="Únete a nuestro Discord para conocer los ejecutores compatibles y obtener ayuda.",discord="Enlace de Discord",copied="Enlace de Discord copiado. Pégalo en tu navegador."},
        Portuguese={heading="%s não é compatível",body="Este executor não consegue executar o Cokeboys. Usa um executor compatível.",help="Entra no nosso Discord para conhecer os executores compatíveis e obter ajuda.",discord="Link do Discord",copied="Link do Discord copiado. Cola-o no navegador."},
        French={heading="%s n’est pas compatible",body="Cet exécuteur ne peut pas lancer Cokeboys. Utilise un exécuteur compatible.",help="Rejoins notre Discord pour connaître les exécuteurs compatibles et obtenir de l’aide.",discord="Lien Discord",copied="Lien Discord copié. Colle-le dans ton navigateur."},
        Vietnamese={heading="%s không được hỗ trợ",body="Trình thực thi này không thể chạy Cokeboys. Hãy chuyển sang trình thực thi được hỗ trợ.",help="Tham gia Discord để tìm trình thực thi được hỗ trợ và nhận trợ giúp.",discord="Liên kết Discord",copied="Đã sao chép liên kết Discord. Hãy dán vào trình duyệt."},
        Indonesian={heading="%s tidak didukung",body="Executor ini tidak dapat menjalankan Cokeboys. Gunakan executor yang didukung.",help="Bergabunglah ke Discord kami untuk informasi executor yang didukung dan bantuan.",discord="Tautan Discord",copied="Tautan Discord disalin. Tempelkan di browser."},
        Filipino={heading="Hindi suportado ang %s",body="Hindi kayang patakbuhin ng executor na ito ang Cokeboys. Gumamit ng suportadong executor.",help="Sumali sa Discord namin para sa mga suportadong executor at tulong.",discord="Discord Link",copied="Nakopya ang Discord link. I-paste ito sa browser."},
    }
    return translations[language] or translations.English
end


local function showExecutorWarning(name)
    if not ownsStartup() then return end
    destroyGui()
    local player=Players.LocalPlayer
    if not player then releaseStartup() return end
    local gui=Instance.new("ScreenGui")
    gui.Name="CokeboysKeySystem"
    gui.ResetOnSpawn=false
    gui.IgnoreGuiInset=true
    gui.DisplayOrder=1010
    gui.ZIndexBehavior=Enum.ZIndexBehavior.Sibling
    gui.Parent=player:WaitForChild("PlayerGui")
    owner.Gui=gui

    local blur
    pcall(function()
        blur=Instance.new("BlurEffect")
        blur.Name="CokeboysKeyBlur"
        blur.Size=14
        blur.Parent=game:GetService("Lighting")
    end)
    owner.Blur=blur

    local background=Instance.new("ImageLabel")
    background.Name="AuthenticationBackgroundImage"
    background.Size=UDim2.fromScale(1,1)
    background.Position=UDim2.fromScale(0,0)
    background.BackgroundTransparency=1
    background.BorderSizePixel=0
    background.Image=KEY_PAGE_BACKGROUND_ASSET
    background.ImageColor3=Color3.fromRGB(190,190,190)
    background.ImageTransparency=0.28
    background.ScaleType=Enum.ScaleType.Crop
    background.ZIndex=0
    background.Parent=gui
    local backdrop=Instance.new("Frame")
    backdrop.Name="Backdrop"
    backdrop.Size=UDim2.fromScale(1,1)
    backdrop.BackgroundColor3=Color3.fromRGB(4,4,7)
    backdrop.BackgroundTransparency=0.52
    backdrop.BorderSizePixel=0
    backdrop.ZIndex=1
    backdrop.Parent=gui
    local root=Instance.new("Frame")
    root.Name="KeyPageLayout"
    root.AnchorPoint=Vector2.new(0.5,0.5)
    root.Position=UDim2.fromScale(0.5,0.5)
    root.Size=UDim2.fromOffset(470,365)
    root.BackgroundTransparency=1
    root.BorderSizePixel=0
    root.ZIndex=2
    root.Parent=gui
    local scale=Instance.new("UIScale")
    scale.Parent=root
    local card=Instance.new("Frame")
    card.Name="AuthenticationCard"
    card.Size=UDim2.fromScale(1,1)
    card.BackgroundColor3=Color3.fromRGB(9,9,11)
    card.BackgroundTransparency=0.06
    card.BorderSizePixel=0
    card.ClipsDescendants=true
    card.Parent=root
    styleCorner(card,8)
    local cardStroke=styleStroke(card,Color3.fromRGB(55,55,64))
    cardStroke.Name="AuthenticationBorder"
    cardStroke.Thickness=1.25
    cardStroke.Transparency=0.08
    cardStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local outerGlow=styleStroke(card,Color3.fromRGB(78,78,88))
    outerGlow.Name="AuthenticationBorderGlow"
    outerGlow.Thickness=2
    outerGlow.Transparency=0.72
    outerGlow.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local underline=Instance.new("Frame")
    underline.Name="BrandUnderline"
    underline.Size=UDim2.fromOffset(46,3)
    underline.Position=UDim2.fromOffset(76,47)
    underline.BackgroundColor3=Color3.fromRGB(255,210,31)
    underline.BorderSizePixel=0
    underline.Parent=card
    styleCorner(underline,2)
    local logo=Instance.new("Frame")
    logo.Name="CokeboysPikachuLogo"
    logo.Size=UDim2.fromOffset(32,32)
    logo.Position=UDim2.fromOffset(32,13)
    logo.BackgroundColor3=Color3.fromRGB(255,210,31)
    logo.BorderSizePixel=0
    logo.Parent=card
    styleCorner(logo,7)
    local logoImage=Instance.new("ImageLabel")
    logoImage.Size=UDim2.fromScale(1,1)
    logoImage.BackgroundTransparency=1
    logoImage.Image="rbxthumb://type=Asset&id=128335611339738&w=420&h=420"
    logoImage.ScaleType=Enum.ScaleType.Crop
    logoImage.Parent=logo
    for index,x in ipairs({5,23}) do
        local cheek=Instance.new("Frame")
        cheek.Name="CheekAccent"..index
        cheek.Size=UDim2.fromOffset(4,2)
        cheek.Position=UDim2.fromOffset(x,26)
        cheek.BackgroundColor3=Color3.fromRGB(166,55,63)
        cheek.BackgroundTransparency=0.18
        cheek.BorderSizePixel=0
        cheek.ZIndex=3
        cheek.Parent=logo
        styleCorner(cheek,2)
    end
    local brand=label(card,"COKEBOYS",16,true)
    brand.Position=UDim2.fromOffset(76,18);brand.Size=UDim2.fromOffset(190,22)
    local bolt=label(brand,"⚡",15,true)
    bolt.Name="BrandBoltAccent"
    bolt.Position=UDim2.fromOffset(91,0);bolt.Size=UDim2.fromOffset(18,22)
    bolt.TextColor3=Color3.fromRGB(255,210,31)
    local version=label(card,"v2.3",12,true)
    version.Name="VersionBadge"
    version.Position=UDim2.new(1,-116,0,17);version.Size=UDim2.fromOffset(58,24)
    version.BackgroundTransparency=0;version.BackgroundColor3=Color3.fromRGB(20,20,23)
    version.TextColor3=Color3.fromRGB(255,210,31);version.TextXAlignment=Enum.TextXAlignment.Center
    styleCorner(version,12)
    local versionStroke=styleStroke(version,Color3.fromRGB(84,74,30))
    versionStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local close=button(card,"X",Color3.fromRGB(17,17,20))
    close.Name="CloseButton"
    close.Position=UDim2.new(1,-50,0,13);close.Size=UDim2.fromOffset(32,32);close.TextSize=12
    close.AutoButtonColor=false;close.TextColor3=Color3.fromRGB(205,202,212)
    styleCorner(close,4)
    local closeStroke=styleStroke(close,Color3.fromRGB(31,31,35))
    closeStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local words=compatibilityWords(detectLanguage())
    local heading=label(card,string.format(words.heading,name),24,true)
    heading.Name="CompatibilityHeading"
    heading.Position=UDim2.fromOffset(32,72);heading.Size=UDim2.new(1,-64,0,32)
    heading.TextWrapped=true;heading.TextYAlignment=Enum.TextYAlignment.Top
    local body=label(card,words.body,15,false)
    body.Name="CompatibilityMessage"
    body.Position=UDim2.fromOffset(32,112);body.Size=UDim2.new(1,-64,0,38)
    body.TextWrapped=true;body.TextYAlignment=Enum.TextYAlignment.Top
    local help=label(card,words.help,15,false)
    help.Position=UDim2.fromOffset(32,160);help.Size=UDim2.new(1,-64,0,20)
    help.TextWrapped=true;help.TextYAlignment=Enum.TextYAlignment.Top;help.TextColor3=Color3.fromRGB(183,181,191)
    local discord=button(card,words.discord,Color3.fromRGB(88,101,242))
    discord.Name="CompatibilityDiscordButton"
    discord.Position=UDim2.fromOffset(32,200);discord.Size=UDim2.new(1,-64,0,40)
    discord.TextSize=14;discord.TextColor3=Color3.fromRGB(255,255,255);styleCorner(discord,6)
    local discordStroke=styleStroke(discord,Color3.fromRGB(119,132,255))
    discordStroke.Transparency=0.35;discordStroke.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    local note=label(card,"",13,false)
    note.Name="CompatibilityFooter"
    note.Position=UDim2.fromOffset(32,253);note.Size=UDim2.new(1,-64,0,31)
    note.TextWrapped=true;note.TextColor3=Color3.fromRGB(153,151,164)
    note.Visible=false
    root.Size=UDim2.fromOffset(470,264)
    local textService=game:GetService("TextService")
    local tweenService=game:GetService("TweenService")
    local tweens={}
    local function tint(object,properties)
        if tweens[object] then tweens[object]:Cancel() end
        local animation=tweenService:Create(object,TweenInfo.new(0.14,Enum.EasingStyle.Quad,Enum.EasingDirection.Out),properties)
        tweens[object]=animation
        animation:Play()
    end
    close.MouseEnter:Connect(function() tint(close,{BackgroundColor3=Color3.fromRGB(38,38,44),TextColor3=Color3.fromRGB(255,255,255)}) end)
    close.MouseLeave:Connect(function() tint(close,{BackgroundColor3=Color3.fromRGB(17,17,20),TextColor3=Color3.fromRGB(205,202,212)}) end)
    close.MouseButton1Down:Connect(function() tint(close,{BackgroundColor3=Color3.fromRGB(54,38,43)}) end)
    close.MouseButton1Up:Connect(function() tint(close,{BackgroundColor3=Color3.fromRGB(38,38,44)}) end)
    discord.MouseEnter:Connect(function() tint(discord,{BackgroundColor3=Color3.fromRGB(108,120,255)}) end)
    discord.MouseLeave:Connect(function() tint(discord,{BackgroundColor3=Color3.fromRGB(88,101,242)}) end)
    discord.MouseButton1Down:Connect(function() tint(discord,{BackgroundColor3=Color3.fromRGB(67,78,198)}) end)
    discord.MouseButton1Up:Connect(function() tint(discord,{BackgroundColor3=Color3.fromRGB(108,120,255)}) end)
    local viewportConnection,cameraConnection
    local function resize()
        local camera=workspace.CurrentCamera
        local viewport=camera and camera.ViewportSize or Vector2.new(1280,720)
        local y=72
        for _,entry in ipairs({{heading,32,14},{body,38,12},{help,20,22}}) do
            local object=entry[1]
            local measured=textService:GetTextSize(object.Text,object.TextSize,object.Font,Vector2.new(406,1000))
            local height=math.max(entry[2],math.ceil(measured.Y)+3)
            object.Position=UDim2.fromOffset(32,y);object.Size=UDim2.new(1,-64,0,height)
            y=y+height+entry[3]
        end
        discord.Position=UDim2.fromOffset(32,y)
        y=y+40
        if note.Visible then
            local height=math.max(20,math.ceil(textService:GetTextSize(note.Text,note.TextSize,note.Font,Vector2.new(406,1000)).Y)+3)
            note.Position=UDim2.fromOffset(32,y+12);note.Size=UDim2.new(1,-64,0,height)
            y=y+12+height
        end
        local logicalHeight=y+24
        root.Size=UDim2.fromOffset(470,logicalHeight)
        scale.Scale=math.min(1,math.max(1,viewport.X-24)/470,math.max(1,viewport.Y-24)/logicalHeight)
    end
    local function bindCamera()
        if viewportConnection then viewportConnection:Disconnect() end
        local camera=workspace.CurrentCamera
        viewportConnection=camera and camera:GetPropertyChangedSignal("ViewportSize"):Connect(resize) or nil
        resize()
    end
    cameraConnection=workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(bindCamera)
    gui.Destroying:Connect(function()
        for _,animation in pairs(tweens) do animation:Cancel() end
        if viewportConnection then viewportConnection:Disconnect() end
        if cameraConnection then cameraConnection:Disconnect() end
        if owner.Blur==blur then owner.Blur=nil end
        if blur then pcall(function() blur:Destroy() end) end
        releaseStartup()
    end)
    close.Activated:Connect(function() destroyGui() releaseStartup() end)
    discord.Activated:Connect(function()
        local copied=copyText(DISCORD_INVITE)
        note.Text=copied and words.copied or DISCORD_INVITE
        note.Visible=true
        resize()
    end)
    bindCamera()
end

    showExecutorWarning(name)
    return table.freeze({Open=function() if released or not owner.Gui then return false end owner.Gui.Enabled=true return true end,
        Stop=function() destroyGui() releaseStartup() return true end,
        Snapshot=function() return {phase="unsupported-executor",executor=name,productionReady=false} end})
end
return table.freeze({Detect=unsupportedExecutor,Show=show})

end)()
local __CB_LAUNCHER=(function()
 
local createEntry=__CB_ENTRY
local storageModule=__CB_STORAGE
local createScreen=__CB_SCREEN
local createScope=__CB_SCOPE
local createNativeLoader=__CB_NATIVE_LOADER
local createCompatibleLoader=__CB_COMPATIBLE_LOADER
local createResolver=__CB_RESOLVER
local createKeyValidation=__CB_KEY_VALIDATION
local executorCompatibility=__CB_EXECUTOR_COMPAT
local fields={"product","family","mode","pairId","hubId","scriptId","targetId","wrapperProtocol","sourceId"}
local function same(a,b)
    if type(a)~="table" or type(b)~="table" then return false end
    for _,field in ipairs(fields) do if a[field]~=b[field] then return false end end return true
end
local function create(options)
    local platform=table.freeze(table.clone(options.platform))
    for _,name in ipairs({"getJob","readSubject","request","readLoader","compile","getEnvironment","clock","wallClock","nonce","encode","decode"}) do
        assert(type(platform[name])=="function","Incomplete trusted launcher platform")
    end
    assert(type(platform.environment)=="table" and type(platform.task)=="table" and type(platform.view)=="table"
        and type(platform.io)=="table" and type(platform.placeId)=="number" and type(options.releaseId)=="string"
        and options.releaseId:match("^[%w_-]+$") and #options.releaseId<=64,"Invalid launcher build")
    local environment,job=platform.environment,tostring(platform.getJob())
    local existing=rawget(environment,"__CokeboysLauncherV1")
    if existing~=nil then
        if not (type(existing)=="table" and existing.Protocol=="cb-pvp-launcher-v1" and existing.JobId==job and type(existing.Open)=="function") then
            if type(platform.notice)=="function" then pcall(platform.notice,"Cokeboys is already starting or running. Rejoin before starting another build.") end
            return nil,"rejoin-required"
        end
        existing.Open() return existing
    end
    for _,name in ipairs({"CokeboysScriptLoaded","__CokeboysLoaderController","__CokeboysLuaProtSession","__CokeboysLuaProtPendingStart",
        "__CokeboysPublicLoaderStart","__CokeboysNativeEntryHandoffV1","__CokeboysCompatibleEntryHandoffV1"}) do
        local previous=rawget(environment,name)
        if previous~=nil and previous~=false then
            if type(platform.notice)=="function" then pcall(platform.notice,"Cokeboys is already starting or running. Keep using that session, or rejoin before loading another build.") end
            return nil,"existing-runtime-or-start"
        end
    end
    local blocked=executorCompatibility.Detect(environment)
    if blocked then
        local warningOwner
        local ok,presentation=pcall(executorCompatibility.Show,platform.view,blocked,function()
            if warningOwner and rawget(environment,"__CokeboysLauncherV1")==warningOwner then environment.__CokeboysLauncherV1=nil end
        end)
        if not ok then
            if type(platform.notice)=="function" then pcall(platform.notice,blocked.." is not supported. Please use a supported executor.") end
            return nil,"unsupported-executor"
        end
        warningOwner=table.freeze({Protocol="cb-pvp-launcher-v1",JobId=job,Open=presentation.Open,Stop=presentation.Stop,Snapshot=presentation.Snapshot})
        environment.__CokeboysLauncherV1=warningOwner
        return warningOwner,"unsupported-executor"
    end
    local manifest={native={},compatible={}}
    for _,family in ipairs({"native","compatible"}) do for _,mode in ipairs({"full","lite"}) do
        local target=options.manifest[family][mode]
        assert(target.product=="pvp" and target.family==family and target.mode==mode and target.wrapperProtocol=="cb-pvp-factory-v1","Wrong compiled target")
        for _,field in ipairs(fields) do
            assert(type(target[field])=="string" and #target[field]>=1 and #target[field]<=128 and target[field]:match("^[%w_-]+$"),"Invalid compiled target label")
        end
        assert(#target.pairId<=64,"Pair exceeds backend contract")
        manifest[family][mode]=table.freeze(table.clone(target))
    end end
    local storage=storageModule.Create(platform.io)
    local scope=createScope({task=platform.task,clock=platform.clock})
    local busyScreen
    local resolver=createResolver({request=platform.request,encode=platform.encode,decode=platform.decode,clock=platform.clock,
        wallClock=platform.wallClock,wait=platform.task.wait,bounded=scope.Call,url=options.compatibleUrl,
        requestSeconds=options.requestSeconds,budgetSeconds=options.budgetSeconds,
        onBusy=function(on) local s=busyScreen if s then s.ReportBusy(on) end end})
    local function cancelOuter()
        resolver.CancelPending()
        if not scope.Cancel() then error("Outer request cleanup unverified",0) end
    end
    local entry,screen,owner,preparing,resetPending
    local function current()
        return rawget(environment,"__CokeboysLauncherV1")==owner and tostring(platform.getJob())==job
            and rawget(environment,"__CokeboysRuntimeIntegrationV1")==entry
    end
    local native=createNativeLoader({environment=environment,getJob=platform.getJob,targets=manifest.native,
        progress=platform.providerProgress,
        readLoader=platform.readLoader,compile=platform.compile,getEnvironment=platform.getEnvironment,
        clock=platform.clock,spawn=platform.task.spawn,wait=platform.task.wait})
    local compatible=createCompatibleLoader({environment=environment,getJob=platform.getJob,targets=manifest.compatible,resolver=resolver,
        progress=platform.providerProgress,
        readLoader=platform.readLoader,compile=platform.compile,getEnvironment=platform.getEnvironment,
        clock=platform.clock,spawn=platform.task.spawn,wait=platform.task.wait})
    local compatibleOrigin=options.compatibleUrl:match("^(https://[a-z0-9%.%-]+)/")
    assert(compatibleOrigin,"Invalid compatible validation origin")
    local validateKey=createKeyValidation({request=platform.request,bounded=scope.Call,encode=platform.encode,decode=platform.decode,seconds=options.requestSeconds,
        clock=platform.clock,wait=platform.task.wait,budgetSeconds=options.budgetSeconds,
        compatibleUrl=compatibleOrigin.."/validatekey"})
    entry=createEntry({environment=environment,getJob=platform.getJob,readSubject=platform.readSubject,manifest=manifest,onStarted=platform.reportAccount,
        save=storage.Save,clear=storage.Clear,validateKey=validateKey,cancelRequests=cancelOuter,
        prepare=function(target,key,subject,register,isCurrent,admitStart)
            assert(current() and preparing==nil,"Outer preparation already owned")
            local record={target=target,isCurrent=isCurrent} preparing=record
            local loader=target.family=="native" and native or compatible
            local ok,result,why=pcall(loader,target,key,subject,register,isCurrent,admitStart)
            if preparing==record then preparing=nil end
            if not ok then error("Protected startup could not be confirmed",0) end
            return result,why
        end})
    local function ensureScreen()
        if not screen then
            screen=createScreen({task=platform.task,isCurrent=current,entry=entry,storage=storage,view=platform.view,
                clock=platform.clock,slowNoticeSeconds=options.slowNoticeSeconds or 110,
                readPreferredMode=platform.readPreferredMode,autoResume=options.autoResume==true,onViewError=platform.notice})
            busyScreen=screen
        end
        return screen
    end
    owner=table.freeze({Protocol="cb-pvp-launcher-v1",JobId=job,ReleaseId=options.releaseId,
        Open=function()
            if not current() then return false end
            if environment.CokeboysGuiHidden==true and entry.Snapshot().phase=="running" then return true end
            if entry.Focus() then return true end
            local ok,opened=pcall(function() return ensureScreen().Open() end)
            if not ok and type(platform.notice)=="function" then pcall(platform.notice,"Cokeboys could not open the key screen. Please rejoin and try again.") end
            return ok and opened==true
        end,
        PlatformFor=function(identity)
            local record=preparing
            assert(current() and record and same(identity,record.target) and record.isCurrent(),"No matching protected preparation")
            local legacy=platform.legacy or {}
            return table.freeze({task=platform.task,clock=platform.clock,wallClock=platform.wallClock,nonce=platform.nonce,
                request=identity.family=="native" and platform.request or legacy.request,syn=legacy.syn,http=legacy.http,http_request=legacy.http_request,
                encode=platform.encode,decode=platform.decode,
                preferences=platform.preferences,locales=platform.locales,
                readEntry=function() if current() then return entry end return nil end,
                requestReset=function(confirmed)
                    if not current() or confirmed~=true or resetPending then return false end
                    local state=entry.Snapshot()
                    if state.phase~="running" then return false end
                    local record={mode=state.currentMode,generation=state.coordinator and state.coordinator.generation}
                    resetPending=record
                     
                    local scheduled=pcall(platform.task.spawn,function()
                        if resetPending~=record or not current() then return end
                        local latest=entry.Snapshot()
                        if latest.phase~="running" or latest.currentMode~=record.mode
                            or not latest.coordinator or latest.coordinator.generation~=record.generation then
                            resetPending=nil return
                        end
                        local ok=pcall(function() ensureScreen().RequestReset(true) end)
                        if resetPending==record then resetPending=nil end
                        if not ok and current() and type(platform.notice)=="function" then
                            pcall(platform.notice,"Cokeboys could not finish resetting the key. Please rejoin and try again.")
                        end
                    end)
                    if not scheduled then resetPending=nil return false end
                    return true
                end})
        end,
        Stop=function()
            if not current() then return false end
            if resetPending then return false end
            local done=entry.Stop()
            if not done then return false end
            if screen then local clean=screen.Destroy() if not clean then return false end screen=nil end
            return scope.Verify()
        end,
        Snapshot=function()
            local state=entry.Snapshot()
            return {current=current(),phase=state.phase,currentMode=state.currentMode,admittedFamily=state.admittedFamily,
                startupStage=state.startupStage,startupCode=state.startupCode,startupDecision=state.startupDecision,
                preparing=preparing~=nil,outerRequestsClean=scope.Verify(),screen=screen and screen.Snapshot() or nil,productionReady=false}
        end})
    environment.__CokeboysLauncherV1=owner
    owner.Open()
    return owner
end
return create

end)()
local __CB_SHA=(function()
 
local K={
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2}
local bxor,band,bnot,rshift,rotate=bit32.bxor,bit32.band,bit32.bnot,bit32.rshift,bit32.rrotate
local function digest(raw)
    assert(type(raw)=="string" and #raw<=200000,"Locale data exceeds integrity bound")
    local length=#raw
    local bits=length*8
    local tail=string.char(0,0,0,0,band(rshift(bits,24),255),band(rshift(bits,16),255),band(rshift(bits,8),255),band(bits,255))
    local data=raw..string.char(128)..string.rep(string.char(0),(55-length)%64)..tail
    local state={0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19}
    local w={}
    for offset=1,#data,64 do
        for i=0,15 do
            local a,b,c,d=string.byte(data,offset+i*4,offset+i*4+3)
            w[i+1]=a*16777216+b*65536+c*256+d
        end
        for i=17,64 do
            local x,y=w[i-15],w[i-2]
            local s0=bxor(rotate(x,7),rotate(x,18),rshift(x,3))
            local s1=bxor(rotate(y,17),rotate(y,19),rshift(y,10))
            w[i]=(w[i-16]+s0+w[i-7]+s1)%4294967296
        end
        local a,b,c,d,e,f,g,h=table.unpack(state)
        for i=1,64 do
            local s1=bxor(rotate(e,6),rotate(e,11),rotate(e,25))
            local choose=bxor(band(e,f),band(bnot(e),g))
            local t1=(h+s1+choose+K[i]+w[i])%4294967296
            local s0=bxor(rotate(a,2),rotate(a,13),rotate(a,22))
            local majority=bxor(band(a,b),band(a,c),band(b,c))
            local t2=(s0+majority)%4294967296
            h=g g=f f=e e=(d+t1)%4294967296 d=c c=b b=a a=(t1+t2)%4294967296
        end
        for i,value in ipairs({a,b,c,d,e,f,g,h}) do state[i]=(state[i]+value)%4294967296 end
    end
    local hex={}
    for i,value in ipairs(state) do hex[i]=string.format("%08x",value) end
    return table.concat(hex)
end
return digest

end)()
local __CB_LOCALE_MANIFEST=(function()
 
return {baseUrl="https://raw.githubusercontent.com/cokeboysclient/cokeboys-bloxfruits/refs/heads/main/locales/",manifest={Filipino={version="pvp-34db474695af092f6a0b87f4",rows=1771,bytes=134251,sha256="c5bb58780d26101e96d50ed9e5a2d4575799abaccb432ceecd91009200233cb2",url="https://raw.githubusercontent.com/cokeboysclient/cokeboys-bloxfruits/refs/heads/main/locales/pvp-34db474695af092f6a0b87f4/filipino.json"},French={version="pvp-34db474695af092f6a0b87f4",rows=1771,bytes=138306,sha256="149990a73314cc95288d94e61d8263e551bf5e80225df9e6d6c8c7027f13623c",url="https://raw.githubusercontent.com/cokeboysclient/cokeboys-bloxfruits/refs/heads/main/locales/pvp-34db474695af092f6a0b87f4/french.json"},Indonesian={version="pvp-34db474695af092f6a0b87f4",rows=1771,bytes=127801,sha256="eb8471bbcb771ec187ded4633012d25a7243e68ca1cc378329afcfe434f268d1",url="https://raw.githubusercontent.com/cokeboysclient/cokeboys-bloxfruits/refs/heads/main/locales/pvp-34db474695af092f6a0b87f4/indonesian.json"},Portuguese={version="pvp-34db474695af092f6a0b87f4",rows=1771,bytes=132082,sha256="696b4dde6405154adf327198d6c204bd98ea13ed25a3e18b38efebad505ca0fe",url="https://raw.githubusercontent.com/cokeboysclient/cokeboys-bloxfruits/refs/heads/main/locales/pvp-34db474695af092f6a0b87f4/portuguese.json"},Spanish={version="pvp-34db474695af092f6a0b87f4",rows=1771,bytes=135505,sha256="9aa76607f0d98322c961b1f4107bbd392062ebe5e47ff60328a33e7f54f62534",url="https://raw.githubusercontent.com/cokeboysclient/cokeboys-bloxfruits/refs/heads/main/locales/pvp-34db474695af092f6a0b87f4/spanish.json"},Vietnamese={version="pvp-34db474695af092f6a0b87f4",rows=1771,bytes=146654,sha256="1880deba64249d9fc8c67a4c49615a3dd778b9b8e9d7b4c071c8630753cee5d6",url="https://raw.githubusercontent.com/cokeboysclient/cokeboys-bloxfruits/refs/heads/main/locales/pvp-34db474695af092f6a0b87f4/vietnamese.json"}}}

end)()
local __CB_LOCALE_STORE=(function()
 
local sha256=__CB_SHA
local createScope=__CB_SCOPE
local languages={Spanish=true,Portuguese=true,French=true,Vietnamese=true,Indonesian=true,Filipino=true}
local function create(options)
    options=table.freeze(table.clone(options))
    assert(type(options.request)=="function" and type(options.decode)=="function" and type(options.manifest)=="table",
        "Missing compiled locale platform")
    local manifests={}
    for language,record in pairs(options.manifest) do
        assert(languages[language] and type(record)=="table" and type(record.version)=="string" and record.version:match("^[%w_-]+$")
            and #record.version<=80 and type(record.bytes)=="number" and record.bytes%1==0 and record.bytes>=2 and record.bytes<=200000
            and type(record.rows)=="number" and record.rows%1==0 and record.rows>=1 and record.rows<=3000
            and type(record.sha256)=="string" and #record.sha256==64 and record.sha256:match("^[0-9a-f]+$")
            and type(record.url)=="string" and record.url==options.baseUrl..record.version.."/"..language:lower()..".json",
            "Invalid compiled locale manifest")
        manifests[language]=table.freeze(table.clone(record))
    end
    assert(type(options.baseUrl)=="string" and #options.baseUrl<=160 and options.baseUrl:match("^https://[%w%.%-]+/[%w/_%-]+/$")
        and type(options.seconds)=="number" and options.seconds>0 and options.seconds<=5,"Invalid locale delivery bound")
    local cache={}
    local function validate(raw,language,record)
        if type(raw)~="string" or #raw~=record.bytes then return nil end
        if sha256(raw)~=record.sha256 then return nil end
        local ok,value=pcall(options.decode,raw)
        if not ok or type(value)~="table" or value.schema~="cb-interface-locale-v2" or value.version~=record.version
            or value.language~=language or type(value.sources)~="table" or type(value.translations)~="table" then return nil end
        local fields=0 for key in pairs(value) do
            if key~="schema" and key~="version" and key~="language" and key~="sources" and key~="translations" then return nil end fields+=1
        end
        if fields~=5 then return nil end
        local function rows(data)
            local count=0
            for index,text in pairs(data) do
                if type(index)~="number" or index%1~=0 or index<1 or index>record.rows or type(text)~="string" or #text>4096 then return false end
                count+=1
            end
            return count==record.rows
        end
        if not rows(value.sources) or not rows(value.translations) then return nil end
        return table.freeze({sources=table.freeze(table.clone(value.sources)),translations=table.freeze(table.clone(value.translations))})
    end
    return table.freeze({ForOwner=function(isCurrent)
        local scope=createScope({task=options.task,clock=options.clock})
        local closed,busy=false,false
        local function current() local ok,value=pcall(isCurrent) return not closed and ok and value==true end
        local function get(language)
            if not current() or language=="English" then return nil end
            local record=type(language)=="string" and manifests[language] or nil
            if not record or busy then return nil end
            if cache[language] then return cache[language] end
            busy=true
            local file="Cokeboys_locale_"..record.sha256..".json"
            local io=options.io or {}
            local pack
            if type(io.read)=="function" then
                local ok,raw=pcall(io.read,file)
                if ok then pack=validate(raw,language,record) end
            end
            if not current() then busy=false return nil end
            if not pack then
                local ok,response=scope.Call(options.request,{Url=record.url,Method="GET",Timeout=options.seconds},options.seconds,current)
                if ok and current() and type(response)=="table" and tonumber(response.StatusCode or response.status_code or response.Status or response.status)==200 then
                    local raw=response.Body or response.body
                    pack=validate(raw,language,record)
                    if pack and current() and type(io.write)=="function" then pcall(io.write,file,raw) end
                end
            end
            if not current() then busy=false return nil end
            if pack then cache[language]=pack end
            busy=false return pack
        end
        return table.freeze({Get=function(language)
                local ok,result=pcall(get,language)
                if not ok then busy=false return nil end
                return result
            end,
            Close=function() closed=true scope.Cancel() return scope.Verify() end,
            Verify=function() return closed and scope.Verify() end})
    end})
end
return create

end)()
local __CB_PREFS=(function()
 
local choices=table.freeze({"Auto","English","Spanish","Portuguese","French","Vietnamese","Indonesian","Filipino"})
local names=table.freeze({Auto="Auto Detect",English="English",Spanish="Español",Portuguese="Português (Brasil)",
    French="Français",Vietnamese="Tiếng Việt",Indonesian="Bahasa Indonesia",Filipino="Filipino"})
local function create(options)
    local io,decode,encode=options.io,options.decode,options.encode
    local language,mode,remember=nil,nil,false
    local detectedLanguage=nil
    local loadedLanguage,loadedMode=false,false
    local languageDurable,modeDurable=false,false
    local function read(file)
        if type(io.read)~="function" then return nil end
        local ok,raw=pcall(io.read,file)
        if not ok or type(raw)~="string" or #raw>4096 then return nil end
        local valid,data=pcall(decode,raw)
        return valid and type(data)=="table" and data or nil
    end
    local function write(file,data)
        if type(io.write)~="function" then return false end
        local ok,raw=pcall(encode,data)
        if not ok or type(raw)~="string" or #raw>4096 then return false end
        local done,value=pcall(io.write,file,raw)
        return done and value~=false
    end
    local function loadLanguage()
        if loadedLanguage then return end loadedLanguage=true
        local data=read("CokeboysLanguage_v1.json")
        language=data and type(data.language)=="string" and names[data.language] and data.language or "Auto"
    end
    local function loadMode()
        if loadedMode then return end loadedMode=true
        local data=read("CokeboysLoader_v2.json")
        if data and data.version==1 and (data.experience=="full" or data.experience=="lite") then
            mode=data.experience remember=data.rememberExperience==true
        end
    end
    local function effective()
        loadLanguage()
        if language~="Auto" then return language end
        if detectedLanguage then return detectedLanguage end
        local ok,value=pcall(options.detectLanguage)
        detectedLanguage=ok and value~="Auto" and type(value)=="string" and names[value] and value or "English"
        return detectedLanguage
    end
    return table.freeze({
        Choices=choices,Names=names,
        ReadLanguage=function() loadLanguage() return language end,
        EffectiveLanguage=effective,
        SaveLanguage=function(value)
            if type(value)~="string" or not names[value] then return false,false end
            language=value loadedLanguage=true detectedLanguage=nil
            languageDurable=write("CokeboysLanguage_v1.json",{language=value})
            return true,languageDurable
        end,
        ReadMode=function() loadMode() return mode,remember end,
        SaveMode=function(value,enabled)
            if (value~="full" and value~="lite") or type(enabled)~="boolean" then return false,false end
            mode=value remember=enabled loadedMode=true
            modeDurable=write("CokeboysLoader_v2.json",{version=1,experience=value,rememberExperience=enabled})
            return true,modeDurable
        end,
        ReadPreferredMode=function()
            local ok,held=pcall(options.bypassMode)
            if ok and held==true then return nil end
             
            if type(options.takeCarriedMode)=="function" then
                local took,carried=pcall(options.takeCarriedMode)
                if took and (carried=="full" or carried=="lite") then return carried end
            end
            loadMode() if not remember then return nil end
            return mode
        end,
        Translate=function(value)
            if type(value)~="string" then return value end
            local pack=(options.translations or {})[effective()]
            local text=type(pack)=="table" and pack[value] or nil
            return type(text)=="string" and #text>0 and text or value
        end,
        Snapshot=function()
            loadLanguage() loadMode()
            return {language=language,experience=mode,rememberExperience=remember,
                languageSaved=languageDurable,modeSaved=modeDurable}
        end})
end
return create

end)()
local __CB_BOOT_WORDS=(function()
 
return {Spanish={["Still loading the script. On some devices this takes a few minutes, please wait."]="Todavía cargando el script. En algunos dispositivos tarda unos minutos, espera por favor.",["Cokeboys could not confirm the script started. Rejoin Roblox to try again."]="Cokeboys no pudo confirmar que el script se inició. Vuelve a entrar a Roblox para intentarlo de nuevo.",["LuaProt could not start the script. Please try again in a minute."]="LuaProt no pudo iniciar el script. Inténtalo de nuevo en un minuto.",["The script could not be started. Please try again."]="No se pudo iniciar el script. Inténtalo de nuevo.",["Your last start didn't finish. Press Validate Key to try again, or get a new key if yours expired."]="Tu último inicio no terminó. Pulsa Validar clave para intentarlo de nuevo, o consigue una clave nueva si la tuya expiró.",["NOT RECOMMENDED TO PUT IN AUTO-EXECUTE"]="NO SE RECOMIENDA PONERLO EN AUTO-EXECUTE",["Lots of people are loading. Trying again…"]="Mucha gente está cargando. Reintentando…",["Enter your access key to continue"]="Introduce tu clave para continuar",["Access key"]="Clave de acceso",["Join Discord"]="Únete a Discord",["Validate Key"]="Validar clave",["Cancel"]="Cancelar",["Full Experience"]="Experiencia Completa",["Core Experience"]="Experiencia Esencial",["The complete Cokeboys experience."]="La experiencia completa de Cokeboys.",["A simple, focused Cokeboys experience."]="Una experiencia Cokeboys sencilla y enfocada.",["Classic Experience"]="Experiencia clásica",["Essential Features"]="Funciones esenciales",["Streamlined Interface"]="Interfaz optimizada",["Faster Setup"]="Configuración más rápida",["Launch Full"]="Iniciar Full",["Launch Core"]="Iniciar Core",["Choose Your Experience"]="Elige tu experiencia",["Recommended"]="Recomendado",["All Features"]="Todas las funciones",["Advanced Controls"]="Controles avanzados",["Full Customization"]="Personalización completa",["Remember and skip this screen next time"]="Recordar y omitir esta pantalla la próxima vez",["Choose how you want Cokeboys to run. You can change this later in Settings."]="Elige cómo quieres usar Cokeboys. Puedes cambiarlo más tarde en Ajustes.",["Starting %s..."]="Iniciando %s...",["Enter your access key"]="Introduce tu clave",["Get a Key"]="Obtener clave",["Starting Cokeboys..."]="Iniciando Cokeboys...",["Continue"]="Continuar",["Choose your experience"]="Elige tu experiencia",["Back"]="Atrás",["Reset Key"]="Restablecer clave",["Enter a valid Cokeboys or LuaProt key."]="Introduce una clave válida de Cokeboys o LuaProt.",["Validating key..."]="Validando clave...",["Cokeboys is still starting. Wait, or rejoin before trying again."]="Cokeboys sigue iniciando. Espera o vuelve a entrar antes de intentarlo de nuevo.",["Access could not be verified. Please try again."]="No se pudo verificar el acceso. Inténtalo de nuevo.",["Access could not be confirmed."]="No se pudo confirmar el acceso.",["This account is banned from Cokeboys. Contact support if you think this is a mistake."]="Esta cuenta está baneada de Cokeboys. Contacta con soporte si crees que es un error.",["This key was not found. Check the key or get a new one."]="No se encontró esta clave. Revisa la clave u obtén una nueva.",["This key has expired. Get a new key to continue."]="Esta clave ha caducado. Obtén una clave nueva para continuar.",["Your device changed (new Roblox install or executor), so this key no longer works here. Get a new key to keep playing."]="Tu dispositivo cambió (nueva instalación de Roblox o de executor), así que esta clave ya no funciona aquí. Obtén una clave nueva para seguir jugando.",["This perm key is linked to another account or device. If you reinstalled Roblox or changed executor, use Reset HWID in our Discord."]="Esta clave permanente está vinculada a otra cuenta o dispositivo. Si reinstalaste Roblox o cambiaste de executor, usa Reset HWID en nuestro Discord.",["New key saved. Rejoin Roblox to validate and use it."]="Clave nueva guardada. Vuelve a entrar en Roblox para validarla y usarla.",["The new key could not be saved. Rejoin Roblox and enter it again."]="No se pudo guardar la clave nueva. Vuelve a entrar en Roblox e introdúcela otra vez.",["Cokeboys could not finish cleanup. Rejoin Roblox to continue."]="Cokeboys no pudo terminar la limpieza. Vuelve a entrar en Roblox para continuar.",["Cokeboys could not confirm its current state. Rejoin Roblox to continue."]="Cokeboys no pudo confirmar su estado actual. Vuelve a entrar en Roblox para continuar.",["Could not clear the saved key. Your current session is unchanged."]="No se pudo borrar la clave guardada. Tu sesión actual no ha cambiado.",["Could not preserve your settings. Your current session is unchanged."]="No se pudieron conservar tus ajustes. Tu sesión actual no ha cambiado.",["Reset Key before entering a different key."]="Usa Reset Key antes de introducir otra clave.",["Clear the saved key and stop Cokeboys until you validate a key again? Your configs stay unchanged."]="¿Borrar la clave guardada y detener Cokeboys hasta que valides una clave de nuevo? Tus configuraciones no cambian.",["Your key could not be saved. You may need to enter it again next time."]="No se pudo guardar tu clave. Puede que tengas que introducirla otra vez la próxima vez.",["Preference changed for this session only."]="Preferencia cambiada solo para esta sesión.",["Cokeboys could not complete that action."]="Cokeboys no pudo completar esa acción."},Portuguese={["Still loading the script. On some devices this takes a few minutes, please wait."]="Ainda carregando o script. Em alguns dispositivos isso leva alguns minutos, aguarde.",["Cokeboys could not confirm the script started. Rejoin Roblox to try again."]="O Cokeboys não conseguiu confirmar que o script iniciou. Entre no Roblox de novo para tentar outra vez.",["LuaProt could not start the script. Please try again in a minute."]="O LuaProt não conseguiu iniciar o script. Tente de novo em um minuto.",["The script could not be started. Please try again."]="Não foi possível iniciar o script. Tente de novo.",["Your last start didn't finish. Press Validate Key to try again, or get a new key if yours expired."]="Seu último início não terminou. Toque em Validar chave para tentar de novo, ou pegue uma chave nova se a sua expirou.",["NOT RECOMMENDED TO PUT IN AUTO-EXECUTE"]="NÃO É RECOMENDADO COLOCAR NO AUTO-EXECUTE",["Lots of people are loading. Trying again…"]="Muita gente está carregando. Tentando de novo…",["Enter your access key to continue"]="Digite sua chave para continuar",["Access key"]="Chave de acesso",["Join Discord"]="Entrar no Discord",["Validate Key"]="Validar chave",["Cancel"]="Cancelar",["Full Experience"]="Experiência Completa",["Core Experience"]="Experiência Essencial",["The complete Cokeboys experience."]="A experiência Cokeboys completa.",["A simple, focused Cokeboys experience."]="Uma experiência Cokeboys simples e focada.",["Classic Experience"]="Experiência clássica",["Essential Features"]="Recursos essenciais",["Streamlined Interface"]="Interface otimizada",["Faster Setup"]="Configuração mais rápida",["Launch Full"]="Iniciar Full",["Launch Core"]="Iniciar Core",["Choose Your Experience"]="Escolha sua experiência",["Recommended"]="Recomendado",["All Features"]="Todos os recursos",["Advanced Controls"]="Controles avançados",["Full Customization"]="Personalização completa",["Remember and skip this screen next time"]="Lembrar e pular esta tela na próxima vez",["Choose how you want Cokeboys to run. You can change this later in Settings."]="Escolha como deseja usar o Cokeboys. Você pode alterar isso depois em Configurações.",["Starting %s..."]="Iniciando %s...",["Enter your access key"]="Digite sua chave",["Get a Key"]="Obter chave",["Starting Cokeboys..."]="Iniciando Cokeboys...",["Continue"]="Continuar",["Choose your experience"]="Escolha sua experiência",["Back"]="Voltar",["Reset Key"]="Redefinir chave",["Enter a valid Cokeboys or LuaProt key."]="Digite uma chave válida do Cokeboys ou LuaProt.",["Validating key..."]="Validando chave...",["Cokeboys is still starting. Wait, or rejoin before trying again."]="O Cokeboys ainda está iniciando. Aguarde ou entre de novo antes de tentar outra vez.",["Access could not be verified. Please try again."]="Não foi possível verificar o acesso. Tente novamente.",["Access could not be confirmed."]="Não foi possível confirmar o acesso.",["This account is banned from Cokeboys. Contact support if you think this is a mistake."]="Esta conta foi banida do Cokeboys. Fale com o suporte se achar que é um erro.",["This key was not found. Check the key or get a new one."]="Esta chave não foi encontrada. Verifique a chave ou obtenha uma nova.",["This key has expired. Get a new key to continue."]="Esta chave expirou. Obtenha uma nova chave para continuar.",["Your device changed (new Roblox install or executor), so this key no longer works here. Get a new key to keep playing."]="Seu dispositivo mudou (nova instalação do Roblox ou do executor), então esta chave não funciona mais aqui. Obtenha uma nova chave para continuar jogando.",["This perm key is linked to another account or device. If you reinstalled Roblox or changed executor, use Reset HWID in our Discord."]="Esta chave permanente está vinculada a outra conta ou dispositivo. Se você reinstalou o Roblox ou trocou de executor, use Reset HWID no nosso Discord.",["New key saved. Rejoin Roblox to validate and use it."]="Nova chave salva. Entre de novo no Roblox para validá-la e usá-la.",["The new key could not be saved. Rejoin Roblox and enter it again."]="Não foi possível salvar a nova chave. Entre de novo no Roblox e digite-a outra vez.",["Cokeboys could not finish cleanup. Rejoin Roblox to continue."]="O Cokeboys não conseguiu concluir a limpeza. Entre de novo no Roblox para continuar.",["Cokeboys could not confirm its current state. Rejoin Roblox to continue."]="O Cokeboys não conseguiu confirmar o estado atual. Entre de novo no Roblox para continuar.",["Could not clear the saved key. Your current session is unchanged."]="Não foi possível apagar a chave salva. Sua sessão atual não mudou.",["Could not preserve your settings. Your current session is unchanged."]="Não foi possível manter suas configurações. Sua sessão atual não mudou.",["Reset Key before entering a different key."]="Use Reset Key antes de digitar outra chave.",["Clear the saved key and stop Cokeboys until you validate a key again? Your configs stay unchanged."]="Apagar a chave salva e parar o Cokeboys até você validar uma chave de novo? Suas configurações não mudam.",["Your key could not be saved. You may need to enter it again next time."]="Não foi possível salvar sua chave. Talvez você precise digitá-la de novo na próxima vez.",["Preference changed for this session only."]="Preferência alterada apenas para esta sessão.",["Cokeboys could not complete that action."]="O Cokeboys não conseguiu concluir essa ação."},French={["Still loading the script. On some devices this takes a few minutes, please wait."]="Le script est toujours en cours de chargement. Sur certains appareils, cela prend quelques minutes, patientez.",["Cokeboys could not confirm the script started. Rejoin Roblox to try again."]="Cokeboys n'a pas pu confirmer le démarrage du script. Rejoignez Roblox pour réessayer.",["LuaProt could not start the script. Please try again in a minute."]="LuaProt n'a pas pu démarrer le script. Réessayez dans une minute.",["The script could not be started. Please try again."]="Le script n'a pas pu démarrer. Réessayez.",["Your last start didn't finish. Press Validate Key to try again, or get a new key if yours expired."]="Votre dernier démarrage n'a pas abouti. Appuyez sur Valider la clé pour réessayer, ou obtenez une nouvelle clé si la vôtre a expiré.",["NOT RECOMMENDED TO PUT IN AUTO-EXECUTE"]="DÉCONSEILLÉ DE LE METTRE EN AUTO-EXECUTE",["Lots of people are loading. Trying again…"]="Beaucoup de joueurs chargent. Nouvel essai…",["Enter your access key to continue"]="Entrez votre clé pour continuer",["Access key"]="Clé d’accès",["Join Discord"]="Rejoindre Discord",["Validate Key"]="Valider la clé",["Cancel"]="Annuler",["Full Experience"]="Expérience Complète",["Core Experience"]="Expérience Essentielle",["The complete Cokeboys experience."]="L’expérience Cokeboys complète.",["A simple, focused Cokeboys experience."]="Une expérience Cokeboys simple et ciblée.",["Classic Experience"]="Expérience classique",["Essential Features"]="Fonctions essentielles",["Streamlined Interface"]="Interface optimisée",["Faster Setup"]="Configuration plus rapide",["Launch Full"]="Lancer Full",["Launch Core"]="Lancer Core",["Choose Your Experience"]="Choisissez votre expérience",["Recommended"]="Recommandé",["All Features"]="Toutes les fonctions",["Advanced Controls"]="Contrôles avancés",["Full Customization"]="Personnalisation complète",["Remember and skip this screen next time"]="Mémoriser et ignorer cet écran la prochaine fois",["Choose how you want Cokeboys to run. You can change this later in Settings."]="Choisissez comment utiliser Cokeboys. Vous pourrez modifier ce choix plus tard dans les paramètres.",["Starting %s..."]="Démarrage de %s...",["Enter your access key"]="Entrez votre clé",["Get a Key"]="Obtenir une clé",["Starting Cokeboys..."]="Démarrage de Cokeboys...",["Continue"]="Continuer",["Choose your experience"]="Choisissez votre expérience",["Back"]="Retour",["Reset Key"]="Réinitialiser la clé",["Enter a valid Cokeboys or LuaProt key."]="Entrez une clé Cokeboys ou LuaProt valide.",["Validating key..."]="Validation de la clé...",["Cokeboys is still starting. Wait, or rejoin before trying again."]="Cokeboys démarre encore. Patientez ou reconnectez-vous avant de réessayer.",["Access could not be verified. Please try again."]="L’accès n’a pas pu être vérifié. Réessayez.",["Access could not be confirmed."]="L’accès n’a pas pu être confirmé.",["This account is banned from Cokeboys. Contact support if you think this is a mistake."]="Ce compte est banni de Cokeboys. Contactez le support si vous pensez que c’est une erreur.",["This key was not found. Check the key or get a new one."]="Cette clé est introuvable. Vérifiez-la ou obtenez-en une nouvelle.",["This key has expired. Get a new key to continue."]="Cette clé a expiré. Obtenez une nouvelle clé pour continuer.",["Your device changed (new Roblox install or executor), so this key no longer works here. Get a new key to keep playing."]="Votre appareil a changé (nouvelle installation de Roblox ou de l’executor), cette clé ne fonctionne donc plus ici. Obtenez une nouvelle clé pour continuer à jouer.",["This perm key is linked to another account or device. If you reinstalled Roblox or changed executor, use Reset HWID in our Discord."]="Cette clé permanente est liée à un autre compte ou appareil. Si vous avez réinstallé Roblox ou changé d’executor, utilisez Reset HWID sur notre Discord.",["New key saved. Rejoin Roblox to validate and use it."]="Nouvelle clé enregistrée. Reconnectez-vous à Roblox pour la valider et l’utiliser.",["The new key could not be saved. Rejoin Roblox and enter it again."]="La nouvelle clé n’a pas pu être enregistrée. Reconnectez-vous à Roblox et saisissez-la à nouveau.",["Cokeboys could not finish cleanup. Rejoin Roblox to continue."]="Cokeboys n’a pas pu terminer le nettoyage. Reconnectez-vous à Roblox pour continuer.",["Cokeboys could not confirm its current state. Rejoin Roblox to continue."]="Cokeboys n’a pas pu confirmer son état actuel. Reconnectez-vous à Roblox pour continuer.",["Could not clear the saved key. Your current session is unchanged."]="Impossible d’effacer la clé enregistrée. Votre session actuelle est inchangée.",["Could not preserve your settings. Your current session is unchanged."]="Impossible de conserver vos paramètres. Votre session actuelle est inchangée.",["Reset Key before entering a different key."]="Utilisez Reset Key avant d’entrer une autre clé.",["Clear the saved key and stop Cokeboys until you validate a key again? Your configs stay unchanged."]="Effacer la clé enregistrée et arrêter Cokeboys jusqu’à ce que vous validiez une clé ? Vos configurations restent inchangées.",["Your key could not be saved. You may need to enter it again next time."]="Votre clé n’a pas pu être enregistrée. Vous devrez peut-être la saisir à nouveau la prochaine fois.",["Preference changed for this session only."]="Préférence modifiée pour cette session uniquement.",["Cokeboys could not complete that action."]="Cokeboys n’a pas pu terminer cette action."},Vietnamese={["Still loading the script. On some devices this takes a few minutes, please wait."]="Script vẫn đang tải. Trên một số thiết bị việc này mất vài phút, vui lòng chờ.",["Cokeboys could not confirm the script started. Rejoin Roblox to try again."]="Cokeboys không xác nhận được script đã chạy. Hãy vào lại Roblox để thử lại.",["LuaProt could not start the script. Please try again in a minute."]="LuaProt không thể khởi động script. Vui lòng thử lại sau một phút.",["The script could not be started. Please try again."]="Không thể khởi động script. Vui lòng thử lại.",["Your last start didn't finish. Press Validate Key to try again, or get a new key if yours expired."]="Lần khởi động trước chưa xong. Nhấn Xác nhận key để thử lại, hoặc lấy key mới nếu key của bạn đã hết hạn.",["NOT RECOMMENDED TO PUT IN AUTO-EXECUTE"]="KHÔNG NÊN ĐẶT VÀO AUTO-EXECUTE",["Lots of people are loading. Trying again…"]="Nhiều người đang tải. Đang thử lại…",["Enter your access key to continue"]="Nhập key để tiếp tục",["Access key"]="Key truy cập",["Join Discord"]="Tham gia Discord",["Validate Key"]="Xác nhận key",["Cancel"]="Hủy",["Full Experience"]="Trải Nghiệm Đầy Đủ",["Core Experience"]="Trải Nghiệm Cốt Lõi",["The complete Cokeboys experience."]="Trải nghiệm Cokeboys hoàn chỉnh.",["A simple, focused Cokeboys experience."]="Trải nghiệm Cokeboys đơn giản và tập trung.",["Classic Experience"]="Trải nghiệm cổ điển",["Essential Features"]="Tính năng thiết yếu",["Streamlined Interface"]="Giao diện tinh gọn",["Faster Setup"]="Thiết lập nhanh hơn",["Launch Full"]="Khởi chạy Full",["Launch Core"]="Khởi chạy Core",["Choose Your Experience"]="Chọn trải nghiệm của bạn",["Recommended"]="Đề xuất",["All Features"]="Tất cả tính năng",["Advanced Controls"]="Điều khiển nâng cao",["Full Customization"]="Tùy chỉnh đầy đủ",["Remember and skip this screen next time"]="Ghi nhớ và bỏ qua màn hình này lần sau",["Choose how you want Cokeboys to run. You can change this later in Settings."]="Chọn cách bạn muốn Cokeboys hoạt động. Bạn có thể thay đổi sau trong Cài đặt.",["Starting %s..."]="Đang khởi động %s...",["Enter your access key"]="Nhập key",["Get a Key"]="Lấy key",["Starting Cokeboys..."]="Đang khởi động Cokeboys...",["Continue"]="Tiếp tục",["Choose your experience"]="Chọn trải nghiệm của bạn",["Back"]="Quay lại",["Reset Key"]="Đặt lại key",["Enter a valid Cokeboys or LuaProt key."]="Nhập key Cokeboys hoặc LuaProt hợp lệ.",["Validating key..."]="Đang xác nhận key...",["Cokeboys is still starting. Wait, or rejoin before trying again."]="Cokeboys vẫn đang khởi động. Hãy chờ, hoặc vào lại trước khi thử lại.",["Access could not be verified. Please try again."]="Không thể xác minh quyền truy cập. Vui lòng thử lại.",["Access could not be confirmed."]="Không thể xác nhận quyền truy cập.",["This account is banned from Cokeboys. Contact support if you think this is a mistake."]="Tài khoản này đã bị cấm khỏi Cokeboys. Liên hệ hỗ trợ nếu bạn nghĩ đây là nhầm lẫn.",["This key was not found. Check the key or get a new one."]="Không tìm thấy key này. Hãy kiểm tra key hoặc lấy key mới.",["This key has expired. Get a new key to continue."]="Key này đã hết hạn. Hãy lấy key mới để tiếp tục.",["Your device changed (new Roblox install or executor), so this key no longer works here. Get a new key to keep playing."]="Thiết bị của bạn đã thay đổi (cài lại Roblox hoặc executor), nên key này không còn dùng được ở đây. Hãy lấy key mới để tiếp tục chơi.",["This perm key is linked to another account or device. If you reinstalled Roblox or changed executor, use Reset HWID in our Discord."]="Key vĩnh viễn này đã gắn với tài khoản hoặc thiết bị khác. Nếu bạn cài lại Roblox hoặc đổi executor, hãy dùng Reset HWID trong Discord của chúng tôi.",["New key saved. Rejoin Roblox to validate and use it."]="Đã lưu key mới. Vào lại Roblox để xác nhận và sử dụng.",["The new key could not be saved. Rejoin Roblox and enter it again."]="Không thể lưu key mới. Vào lại Roblox và nhập lại key.",["Cokeboys could not finish cleanup. Rejoin Roblox to continue."]="Cokeboys không thể dọn dẹp xong. Vào lại Roblox để tiếp tục.",["Cokeboys could not confirm its current state. Rejoin Roblox to continue."]="Cokeboys không thể xác nhận trạng thái hiện tại. Vào lại Roblox để tiếp tục.",["Could not clear the saved key. Your current session is unchanged."]="Không thể xóa key đã lưu. Phiên hiện tại của bạn không thay đổi.",["Could not preserve your settings. Your current session is unchanged."]="Không thể giữ lại cài đặt của bạn. Phiên hiện tại của bạn không thay đổi.",["Reset Key before entering a different key."]="Hãy dùng Reset Key trước khi nhập key khác.",["Clear the saved key and stop Cokeboys until you validate a key again? Your configs stay unchanged."]="Xóa key đã lưu và dừng Cokeboys cho đến khi bạn xác nhận key lại? Cấu hình của bạn được giữ nguyên.",["Your key could not be saved. You may need to enter it again next time."]="Không thể lưu key của bạn. Lần sau bạn có thể phải nhập lại.",["Preference changed for this session only."]="Đã đổi tùy chọn chỉ cho phiên này.",["Cokeboys could not complete that action."]="Cokeboys không thể hoàn tất thao tác đó."},Indonesian={["Still loading the script. On some devices this takes a few minutes, please wait."]="Script masih dimuat. Di beberapa perangkat ini butuh beberapa menit, mohon tunggu.",["Cokeboys could not confirm the script started. Rejoin Roblox to try again."]="Cokeboys tidak bisa memastikan script sudah berjalan. Masuk ulang ke Roblox untuk mencoba lagi.",["LuaProt could not start the script. Please try again in a minute."]="LuaProt tidak bisa menjalankan script. Coba lagi dalam satu menit.",["The script could not be started. Please try again."]="Script tidak bisa dijalankan. Coba lagi.",["Your last start didn't finish. Press Validate Key to try again, or get a new key if yours expired."]="Mulai terakhirmu belum selesai. Tekan Validasi key untuk mencoba lagi, atau ambil key baru jika key-mu sudah kedaluwarsa.",["NOT RECOMMENDED TO PUT IN AUTO-EXECUTE"]="TIDAK DISARANKAN DIMASUKKAN KE AUTO-EXECUTE",["Lots of people are loading. Trying again…"]="Banyak orang sedang memuat. Mencoba lagi…",["Enter your access key to continue"]="Masukkan key untuk melanjutkan",["Access key"]="Key akses",["Join Discord"]="Gabung Discord",["Validate Key"]="Validasi key",["Cancel"]="Batal",["Full Experience"]="Pengalaman Lengkap",["Core Experience"]="Pengalaman Inti",["The complete Cokeboys experience."]="Pengalaman Cokeboys lengkap.",["A simple, focused Cokeboys experience."]="Pengalaman Cokeboys yang sederhana dan terfokus.",["Classic Experience"]="Pengalaman klasik",["Essential Features"]="Fitur penting",["Streamlined Interface"]="Antarmuka ringkas",["Faster Setup"]="Pengaturan lebih cepat",["Launch Full"]="Jalankan Full",["Launch Core"]="Jalankan Core",["Choose Your Experience"]="Pilih pengalaman Anda",["Recommended"]="Disarankan",["All Features"]="Semua fitur",["Advanced Controls"]="Kontrol lanjutan",["Full Customization"]="Kustomisasi penuh",["Remember and skip this screen next time"]="Ingat dan lewati layar ini lain kali",["Choose how you want Cokeboys to run. You can change this later in Settings."]="Pilih cara Cokeboys berjalan. Anda dapat mengubahnya nanti di Pengaturan.",["Starting %s..."]="Memulai %s...",["Enter your access key"]="Masukkan key",["Get a Key"]="Dapatkan key",["Starting Cokeboys..."]="Memulai Cokeboys...",["Continue"]="Lanjutkan",["Choose your experience"]="Pilih pengalaman Anda",["Back"]="Kembali",["Reset Key"]="Reset key",["Enter a valid Cokeboys or LuaProt key."]="Masukkan key Cokeboys atau LuaProt yang valid.",["Validating key..."]="Memvalidasi key...",["Cokeboys is still starting. Wait, or rejoin before trying again."]="Cokeboys masih memulai. Tunggu, atau masuk ulang sebelum mencoba lagi.",["Access could not be verified. Please try again."]="Akses tidak dapat diverifikasi. Silakan coba lagi.",["Access could not be confirmed."]="Akses tidak dapat dikonfirmasi.",["This account is banned from Cokeboys. Contact support if you think this is a mistake."]="Akun ini diblokir dari Cokeboys. Hubungi dukungan jika menurutmu ini kesalahan.",["This key was not found. Check the key or get a new one."]="Key ini tidak ditemukan. Periksa key atau dapatkan yang baru.",["This key has expired. Get a new key to continue."]="Key ini sudah kedaluwarsa. Dapatkan key baru untuk melanjutkan.",["Your device changed (new Roblox install or executor), so this key no longer works here. Get a new key to keep playing."]="Perangkatmu berubah (instal ulang Roblox atau executor), jadi key ini tidak berfungsi lagi di sini. Dapatkan key baru untuk terus bermain.",["This perm key is linked to another account or device. If you reinstalled Roblox or changed executor, use Reset HWID in our Discord."]="Key permanen ini terhubung ke akun atau perangkat lain. Jika kamu menginstal ulang Roblox atau mengganti executor, gunakan Reset HWID di Discord kami.",["New key saved. Rejoin Roblox to validate and use it."]="Key baru disimpan. Masuk ulang ke Roblox untuk memvalidasi dan memakainya.",["The new key could not be saved. Rejoin Roblox and enter it again."]="Key baru tidak dapat disimpan. Masuk ulang ke Roblox dan masukkan lagi.",["Cokeboys could not finish cleanup. Rejoin Roblox to continue."]="Cokeboys tidak dapat menyelesaikan pembersihan. Masuk ulang ke Roblox untuk melanjutkan.",["Cokeboys could not confirm its current state. Rejoin Roblox to continue."]="Cokeboys tidak dapat memastikan statusnya saat ini. Masuk ulang ke Roblox untuk melanjutkan.",["Could not clear the saved key. Your current session is unchanged."]="Key yang tersimpan tidak dapat dihapus. Sesi kamu saat ini tidak berubah.",["Could not preserve your settings. Your current session is unchanged."]="Pengaturanmu tidak dapat dipertahankan. Sesi kamu saat ini tidak berubah.",["Reset Key before entering a different key."]="Gunakan Reset Key sebelum memasukkan key lain.",["Clear the saved key and stop Cokeboys until you validate a key again? Your configs stay unchanged."]="Hapus key yang tersimpan dan hentikan Cokeboys sampai kamu memvalidasi key lagi? Konfigurasimu tetap sama.",["Your key could not be saved. You may need to enter it again next time."]="Key kamu tidak dapat disimpan. Kamu mungkin perlu memasukkannya lagi lain kali.",["Preference changed for this session only."]="Preferensi diubah hanya untuk sesi ini.",["Cokeboys could not complete that action."]="Cokeboys tidak dapat menyelesaikan tindakan itu."},Filipino={["Still loading the script. On some devices this takes a few minutes, please wait."]="Naglo-load pa ang script. Sa ilang device, ilang minuto ito, pakihintay.",["Cokeboys could not confirm the script started. Rejoin Roblox to try again."]="Hindi makumpirma ng Cokeboys na nagsimula ang script. Mag-rejoin sa Roblox para subukan ulit.",["LuaProt could not start the script. Please try again in a minute."]="Hindi masimulan ng LuaProt ang script. Subukan ulit pagkalipas ng isang minuto.",["The script could not be started. Please try again."]="Hindi masimulan ang script. Subukan ulit.",["Your last start didn't finish. Press Validate Key to try again, or get a new key if yours expired."]="Hindi natapos ang huling pagsisimula mo. Pindutin ang I-validate ang key para subukan ulit, o kumuha ng bagong key kung nag-expire na ang sa iyo.",["NOT RECOMMENDED TO PUT IN AUTO-EXECUTE"]="HINDI INIREREKOMENDANG ILAGAY SA AUTO-EXECUTE",["Lots of people are loading. Trying again…"]="Maraming naglo-load. Sinusubukan ulit…",["Enter your access key to continue"]="Ilagay ang key para magpatuloy",["Access key"]="Access key",["Join Discord"]="Sumali sa Discord",["Validate Key"]="I-validate ang key",["Cancel"]="Kanselahin",["Full Experience"]="Full Experience",["Core Experience"]="Core Experience",["The complete Cokeboys experience."]="Ang kumpletong Cokeboys experience.",["A simple, focused Cokeboys experience."]="Isang simple at focused na Cokeboys experience.",["Classic Experience"]="Classic experience",["Essential Features"]="Mahahalagang feature",["Streamlined Interface"]="Mas maayos na interface",["Faster Setup"]="Mas mabilis na setup",["Launch Full"]="Buksan ang Full",["Launch Core"]="Buksan ang Core",["Choose Your Experience"]="Piliin ang iyong experience",["Recommended"]="Inirerekomenda",["All Features"]="Lahat ng feature",["Advanced Controls"]="Advanced na controls",["Full Customization"]="Buong customization",["Remember and skip this screen next time"]="Tandaan at laktawan ang screen na ito sa susunod",["Choose how you want Cokeboys to run. You can change this later in Settings."]="Piliin kung paano tatakbo ang Cokeboys. Maaari mo itong baguhin sa Settings.",["Starting %s..."]="Sinisimulan ang %s...",["Enter your access key"]="Ilagay ang key",["Get a Key"]="Kumuha ng key",["Starting Cokeboys..."]="Sinisimulan ang Cokeboys...",["Continue"]="Magpatuloy",["Choose your experience"]="Piliin ang iyong experience",["Back"]="Bumalik",["Reset Key"]="I-reset ang key",["Enter a valid Cokeboys or LuaProt key."]="Maglagay ng valid na Cokeboys o LuaProt key.",["Validating key..."]="Vina-validate ang key...",["Cokeboys is still starting. Wait, or rejoin before trying again."]="Nagsisimula pa ang Cokeboys. Maghintay, o mag-rejoin bago subukan ulit.",["Access could not be verified. Please try again."]="Hindi ma-verify ang access. Pakisubukan ulit.",["Access could not be confirmed."]="Hindi makumpirma ang access.",["This account is banned from Cokeboys. Contact support if you think this is a mistake."]="Naka-ban ang account na ito sa Cokeboys. Kontakin ang support kung sa tingin mo ay mali ito.",["This key was not found. Check the key or get a new one."]="Hindi nahanap ang key na ito. Suriin ang key o kumuha ng bago.",["This key has expired. Get a new key to continue."]="Expired na ang key na ito. Kumuha ng bagong key para magpatuloy.",["Your device changed (new Roblox install or executor), so this key no longer works here. Get a new key to keep playing."]="Nagbago ang device mo (bagong install ng Roblox o executor), kaya hindi na gumagana rito ang key na ito. Kumuha ng bagong key para makapaglaro ulit.",["This perm key is linked to another account or device. If you reinstalled Roblox or changed executor, use Reset HWID in our Discord."]="Naka-link ang perm key na ito sa ibang account o device. Kung nag-reinstall ka ng Roblox o nagpalit ng executor, gamitin ang Reset HWID sa aming Discord.",["New key saved. Rejoin Roblox to validate and use it."]="Na-save ang bagong key. Mag-rejoin sa Roblox para ma-validate at magamit ito.",["The new key could not be saved. Rejoin Roblox and enter it again."]="Hindi na-save ang bagong key. Mag-rejoin sa Roblox at ilagay ulit ito.",["Cokeboys could not finish cleanup. Rejoin Roblox to continue."]="Hindi natapos ng Cokeboys ang cleanup. Mag-rejoin sa Roblox para magpatuloy.",["Cokeboys could not confirm its current state. Rejoin Roblox to continue."]="Hindi makumpirma ng Cokeboys ang kasalukuyang estado nito. Mag-rejoin sa Roblox para magpatuloy.",["Could not clear the saved key. Your current session is unchanged."]="Hindi ma-clear ang naka-save na key. Walang nagbago sa kasalukuyan mong session.",["Could not preserve your settings. Your current session is unchanged."]="Hindi mapanatili ang settings mo. Walang nagbago sa kasalukuyan mong session.",["Reset Key before entering a different key."]="Gamitin ang Reset Key bago maglagay ng ibang key.",["Clear the saved key and stop Cokeboys until you validate a key again? Your configs stay unchanged."]="I-clear ang naka-save na key at ihinto ang Cokeboys hanggang mag-validate ka ulit ng key? Hindi magbabago ang configs mo.",["Your key could not be saved. You may need to enter it again next time."]="Hindi na-save ang key mo. Baka kailangan mo itong ilagay ulit sa susunod.",["Preference changed for this session only."]="Nabago ang preference para sa session na ito lang.",["Cokeboys could not complete that action."]="Hindi natapos ng Cokeboys ang aksyong iyon."}}

end)()
local __CB_PRESENTATION_SETTINGS=(function()
local function create(options)
    local function read(file)
        if type(options.read)~="function" then return nil end
        local ok,raw=pcall(options.read,file)
        if not ok or type(raw)~="string" or #raw>4*1024*1024 then return nil end
        local valid,value=pcall(options.decode,raw)
        return valid and type(value)=="table" and value or nil
    end
    local function selected()
        local legacy=read("CokeboysConfig_v1.json")
        local store=read("CokeboysProfiles_v1.json")
        local profile
        if store and type(store.profiles)=="table" then
            profile=store.profiles[tostring(store.active or "")]
            if type(profile)~="table" and type(store.order)=="table" then
                for _,id in ipairs(store.order) do
                    local candidate=store.profiles[tostring(id)]
                    if type(candidate)=="table" then profile=candidate break end
                end
            end
        end
        if type(profile)=="table" and type(profile.config)=="table" then return profile.config,store,"CokeboysProfiles_v1.json" end
        return legacy,legacy,"CokeboysConfig_v1.json"
    end
    return table.freeze({
        Read=function()
            local config=selected()
            config=config or {}
            local disabled=config.DisableNotifications==true
            if config.DisableNotifications==nil then disabled=config.NotificationsEnabled==false end
            return {hidden=config.RememberGuiHidden==true and config.GuiHidden==true,notificationsDisabled=disabled,theme=config.UITheme}
        end,
        SaveHidden=function(hidden)
            local config,document,file=selected()
            if not config or config.RememberGuiHidden~=true or type(options.write)~="function" then return false end
            config.GuiHidden=hidden==true
            local ok,raw=pcall(options.encode,document)
            if not ok or type(raw)~="string" or #raw>4*1024*1024 then return false end
            local saved,value=pcall(options.write,file,raw)
            return saved and value~=false
        end,
    })
end
return create

end)()
local __CB_VISIBILITY=(function()
local function chatText(text)
    if type(text)~="string" then return false end
    text=text:lower()
    return (text:match("^%s*/hide%s*$") or text:match("^%s*/e%s+hide%s*$"))~=nil
end
local function emoteText(text)
    return type(text)=="string" and (text:lower():match("^%s*hide%s*$")~=nil or chatText(text))
end
local function create(options)
    local environment=options.environment
    local connections,command,render={},nil,nil
    local active,initialized=false,false
    local last=-math.huge
    local function connect(signal,callback)
        if not signal then return end
        local ok,c=pcall(function() return signal:Connect(callback) end)
        if ok and c then connections[#connections+1]=c end
    end
    local function toggle()
        if not active or environment.CokeboysScriptLoaded==true then return end
        local now=options.clock()
        if now-last<0.75 then return end
        last=now
        environment.CokeboysGuiHidden=environment.CokeboysGuiHidden~=true
        options.settings.SaveHidden(environment.CokeboysGuiHidden)
        if render then render(environment.CokeboysGuiHidden) end
        local notice=environment.__CokeboysAuthNotice
        if type(notice)=="table" and type(notice.setVisible)=="function" then pcall(notice.setVisible,not environment.CokeboysGuiHidden) end
        local notifications=environment.__CokeboysNotifications
        if type(notifications)=="table" and type(notifications.setVisible)=="function" then pcall(notifications.setVisible,not environment.CokeboysGuiHidden) end
    end
    local function stop()
        active=false render=nil
        for _,c in ipairs(connections) do pcall(function() c:Disconnect() end) end
        table.clear(connections)
        if command then
            if environment.__CokeboysHideChatCommand==command then environment.__CokeboysHideChatCommand=nil end
            pcall(function() command:Destroy() end) command=nil
        end
    end
    return table.freeze({
        Mount=function(callback)
            if not initialized then
                initialized=true
                environment.CokeboysGuiHidden=environment.CokeboysGuiHidden==true or options.settings.Read().hidden
            end
            render=callback
            if not active then
                active=true last=-math.huge
                connect(options.player.Chatted,function(text) if chatText(text) then toggle() end end)
                local ok,chat=pcall(options.chat)
                if ok and chat then
                    connect(chat.SendingMessage,function(message) if message and chatText(message.Text) then toggle() end end)
                    local commands=chat:FindFirstChild("TextChatCommands")
                    if commands then
                        local bound={}
                        local function bind(item)
                            if not item:IsA("TextChatCommand") or bound[item] then return end
                            local a,b=tostring(item.PrimaryAlias or ""):lower(),tostring(item.SecondaryAlias or ""):lower()
                            if a~="/e" and a~="/emote" and b~="/e" and b~="/emote" then return end
                            bound[item]=true
                            connect(item.Triggered,function(_,text) if emoteText(text) then toggle() end end)
                        end
                        for _,item in ipairs(commands:GetChildren()) do bind(item) end
                        connect(commands.ChildAdded,bind)
                        command=options.newCommand()
                        command.Name="CokeboysHideCmd" command.PrimaryAlias="/hide" command.SecondaryAlias="/cbhide"
                        connect(command.Triggered,toggle)
                        command.Parent=commands environment.__CokeboysHideChatCommand=command
                    end
                end
            end
            callback(environment.CokeboysGuiHidden==true)
        end,
        Stop=stop,
    })
end
return create

end)()
local __CB_NOTIFICATION_PRESENTATION=(function()
 
local function create(options)
    local Instance,Color3,UDim2,UDim,Vector2,Enum=options.Instance,options.Color3,options.UDim2,options.UDim,options.Vector2,options.Enum
    local task,os,TweenService,TweenInfo=options.task,{clock=options.clock},options.tweenService,options.TweenInfo
    local game={GetService=function(_,name) assert(name=="TextService") return options.textService end}
    local getgenv=function() return options.environment end
    local _G=options.globals
    local GUI={Parent=options.parent}
    local Settings={DisableNotifications=false}
    local _isMobile=options.isMobile()==true
    local notify
    local C={PANEL=Color3.fromRGB(20,19,24),ROW=Color3.fromRGB(27,26,32),ACCENT=Color3.fromRGB(238,190,40),
        BORDER=Color3.fromRGB(53,49,57),TEXT=Color3.fromRGB(245,243,236),SUBTEXT=Color3.fromRGB(245,243,236),FONT=Enum.Font.GothamMedium,FONT_BOLD=Enum.Font.GothamBold}
    local theme=options.theme or {}
    local function rgb(value,fallback)
        if type(value)~="table" then return fallback end
        local r,g,b=tonumber(value[1]),tonumber(value[2]),tonumber(value[3])
        if not r or not g or not b or r~=r or g~=g or b~=b then return fallback end
        return Color3.fromRGB(math.clamp(r,0,255),math.clamp(g,0,255),math.clamp(b,0,255))
    end
    C.PANEL=rgb(theme.Panel,C.PANEL)
    local card=rgb(theme.Card,Color3.fromRGB(34,32,39))
    C.ROW=C.PANEL:Lerp(card,.55) C.ACCENT=rgb(theme.Accent,C.ACCENT)
    C.TEXT=rgb(theme.Text,C.TEXT) C.SUBTEXT=C.TEXT C.BORDER=card:Lerp(C.TEXT,.13)
    local words=setmetatable({}, {__mode="k"})
    local function bindLocalizedProperty(object,property,text)
        words[object]={property=property,text=text}
        object[property]=options.translate(text)
    end
local function corner(r,p) local c=Instance.new("UICorner"); c.CornerRadius=UDim.new(0,r); c.Parent=p end
local function pad(t,b,l,r,p) local u=Instance.new("UIPadding"); u.PaddingTop=UDim.new(0,t); u.PaddingBottom=UDim.new(0,b); u.PaddingLeft=UDim.new(0,l); u.PaddingRight=UDim.new(0,r); u.Parent=p end
local function stroke(th,col,p)
    local s=Instance.new("UIStroke")
    s.Thickness=th
    s.Color=col
     
     
     
    s.ApplyStrokeMode=Enum.ApplyStrokeMode.Border
    s.Parent=p
    return s
end
local function listLayout(p,gap,dir)
    local l=Instance.new("UIListLayout"); l.Padding=UDim.new(0,gap or 0)
    l.FillDirection=dir or Enum.FillDirection.Vertical; l.SortOrder=Enum.SortOrder.LayoutOrder; l.Parent=p; return l
end

local function makeLabel(parent, text, size, color, font, xalign, wrapped)
    local l=Instance.new("TextLabel"); l.BackgroundTransparency=1
    bindLocalizedProperty(l,"Text",text); l.TextSize=size; l.TextColor3=color or C.TEXT
    l.Font=font or C.FONT; l.TextXAlignment=xalign or Enum.TextXAlignment.Left
    if wrapped==true then
        l.TextWrapped=true
        l.TextYAlignment=Enum.TextYAlignment.Top
    end
    l.Parent=parent; return l
end

local notifGui,notifStack
 
;(function()
    local previous=getgenv().__CokeboysNotifications
    if previous and previous.cleanup then pcall(previous.cleanup) end
    local manager={entries={},history={},historyOrder={},alive=true,sequence=0}
    getgenv().__CokeboysNotifications=manager
    notifGui=Instance.new("ScreenGui");notifGui.Name="CokeboysNotif";notifGui.ResetOnSpawn=false
    notifGui.DisplayOrder=999;notifGui.ZIndexBehavior=Enum.ZIndexBehavior.Sibling;notifGui.Parent=GUI.Parent
    notifStack=Instance.new("Frame");notifStack.Name="NotificationStack";notifStack.AnchorPoint=Vector2.new(1,1)
    notifStack.Position=UDim2.new(1,-18,1,-70);notifStack.Size=UDim2.new(0,_isMobile and 340 or 374,1,-100)
    notifStack.BackgroundTransparency=1;notifStack.Parent=notifGui
    local layout=listLayout(notifStack,8)
    layout.VerticalAlignment=Enum.VerticalAlignment.Bottom;layout.HorizontalAlignment=Enum.HorizontalAlignment.Right
    layout.SortOrder=Enum.SortOrder.LayoutOrder
    local durations={info=5.5,progress=8,success=4.5,warning=7,error=9}
    local function inferKind(message)
        local text=message:lower()
        for _,word in ipairs({"failed","error","could not","cannot","expired","unsupported"}) do
            if text:find(word,1,true) then return "error" end
        end
        for _,word in ipairs({"warning","needs attention","paused","timed out","unavailable","blocked"}) do
            if text:find(word,1,true) then return "warning" end
        end
        for _,word in ipairs({"complete","cleared","defeated","obtained","collected","saved","success","detected","spawned","equipped","request sent"}) do
            if text:find(word,1,true) then return "success" end
        end
        return "info"
    end
    local width=_isMobile and 340 or 374
    local maxEntries=_isMobile and 2 or 5
    local dismiss,trim,resize
    local function cancelTimer(entry)
        if entry.timer then pcall(task.cancel,entry.timer);entry.timer=nil end
        if entry.barTween then entry.barTween:Cancel();entry.barTween=nil end
    end
    local function animate(entry,channel,object,properties,duration,style,direction)
        if entry.tweens[channel] then entry.tweens[channel]:Cancel() end
        local animation=TweenService:Create(object,TweenInfo.new(duration,style or Enum.EasingStyle.Quad,direction or Enum.EasingDirection.Out),properties)
        entry.tweens[channel]=animation;animation:Play();return animation
    end
    local function arm(entry)
        cancelTimer(entry)
        if entry.closed then return end
        entry.lifeTrack.Visible=not entry.persistent
        entry.lifeBar.Size=UDim2.new(math.clamp(entry.remaining/entry.duration,0,1),0,1,0)
        if entry.closed or entry.paused or entry.persistent then return end
        entry.deadline=os.clock()+entry.remaining
        entry.barTween=TweenService:Create(entry.lifeBar,TweenInfo.new(entry.remaining,Enum.EasingStyle.Linear),{Size=UDim2.new(0,0,1,0)})
        entry.barTween:Play()
        entry.timer=task.delay(entry.remaining,function()
            entry.timer=nil
            if manager.alive and not entry.closed then dismiss(entry,false) end
        end)
    end
    local function paint(entry)
        entry.card.BackgroundColor3=entry.paused and C.PANEL:Lerp(Color3.new(1,1,1),.035) or C.PANEL
        entry.border.Color=C.BORDER;entry.title.TextColor3=C.ACCENT;entry.body.TextColor3=C.TEXT
        entry.title.Font=C.FONT_BOLD;entry.body.Font=C.FONT;entry.close.Font=C.FONT
        entry.close.BackgroundColor3=C.ROW;entry.close.TextColor3=C.SUBTEXT
        entry.art.BackgroundColor3=C.ACCENT:Lerp(C.PANEL,.88);entry.artStroke.Color=C.ACCENT
        entry.lifeTrack.BackgroundColor3=C.BORDER;entry.lifeBar.BackgroundColor3=C.ACCENT
    end
    local function measure(entry)
        local size=game:GetService("TextService"):GetTextSize(entry.body.Text,entry.body.TextSize,entry.body.Font,Vector2.new(math.max(80,width-(_isMobile and 58 or 80)),1000))
         
         
         
        entry.height=_isMobile and math.clamp(44+size.Y,54,74) or math.clamp(49+size.Y,70,96)
        entry.slot.Size=UDim2.fromOffset(width,entry.height);entry.card.Size=entry.slot.Size
    end
    local function dispose(entry,destroySlot)
        entry.closed=true;cancelTimer(entry)
        if entry.exitTimer then pcall(task.cancel,entry.exitTimer);entry.exitTimer=nil end
        for _,animation in pairs(entry.tweens) do animation:Cancel() end
        for _,connection in ipairs(entry.connections) do connection:Disconnect() end
        table.clear(entry.connections);table.clear(entry.tweens)
        local index=table.find(manager.entries,entry);if index then table.remove(manager.entries,index) end
        if destroySlot and entry.slot.Parent then entry.slot:Destroy() end
    end
    dismiss=function(entry,immediate)
        if immediate then dispose(entry,true);return end
        if entry.closed then return end
        entry.closed=true;cancelTimer(entry)
        animate(entry,"motion",entry.card,{Position=UDim2.fromOffset(width+20,0),BackgroundTransparency=.18},.24,Enum.EasingStyle.Quad,Enum.EasingDirection.In)
        entry.exitTimer=task.delay(.24,function() entry.exitTimer=nil;dispose(entry,true) end)
    end
    trim=function(keep)
        local budget=math.max(96,notifStack.AbsoluteSize.Y)
        local total=0
        for _,entry in ipairs(manager.entries) do total+=entry.height+8 end
        while #manager.entries>1 and (#manager.entries>maxEntries or total-8>budget) do
             
            local oldest=manager.entries[manager.entries[1]==keep and 2 or 1]
            total-=oldest.height+8;dismiss(oldest,true)
        end
    end
    resize=function()
        if not manager.alive then return end
        local available=notifGui.AbsoluteSize.X
        width=math.min(_isMobile and 260 or 374,math.max(160,available-36))
        if _isMobile then
             
            notifStack.AnchorPoint=Vector2.new(1,1)
            notifStack.Position=UDim2.new(1,-18,1,-70)
            notifStack.Size=UDim2.fromOffset(width,math.max(74,math.min(156,notifGui.AbsoluteSize.Y-112)))
            layout.VerticalAlignment=Enum.VerticalAlignment.Bottom
        else
            notifStack.Size=UDim2.new(0,width,1,-100)
        end
        for _,entry in ipairs(manager.entries) do measure(entry) end
        trim()
    end
    function manager.clear()
        while #manager.entries>0 do dismiss(manager.entries[1],true) end
        table.clear(manager.history);table.clear(manager.historyOrder)
        manager.lastSignature=nil
    end
    function manager.setVisible(visible)
        if not manager.alive then return end
        notifGui.Enabled=visible==true
        if visible~=true then
             
             
            for _,entry in ipairs(manager.entries) do
                if entry.paused and not entry.closed then
                    entry.paused=false;arm(entry)
                    if entry.tweens.surface then entry.tweens.surface:Cancel();entry.tweens.surface=nil end
                    entry.card.BackgroundColor3=C.PANEL
                end
            end
        end
    end
    function manager.refresh()
        if not manager.alive then return end
        for _,entry in ipairs(manager.entries) do
            for _,channel in ipairs({"surface","close"}) do
                if entry.tweens[channel] then entry.tweens[channel]:Cancel();entry.tweens[channel]=nil end
            end
            paint(entry);measure(entry)
        end
        trim()
    end
    function manager.cleanup(guiDestroying)
        if not manager.alive then return end
        manager.alive=false;manager.clear()
        if manager.sizeConnection then manager.sizeConnection:Disconnect() end
        if manager.destroyConnection then manager.destroyConnection:Disconnect() end
        if not guiDestroying and notifGui.Parent then notifGui:Destroy() end
        if getgenv().__CokeboysNotifications==manager then
            getgenv().__CokeboysNotifications=nil;_G.__CokeboysRefreshNotificationsTheme=nil
        end
    end
    function manager.send(title,message,duration,options)
        if not manager.alive or Settings.DisableNotifications==true or not notifGui.Parent then return false end
        if type(duration)=="table" then options=duration;duration=nil end
        options=type(options)=="table" and options or {}
        title=tostring(title or "Cokeboys");message=tostring(message or "")
        if message=="" then return false end
        local kind=tostring(options.kind or inferKind(message)):lower()
        if not durations[kind] then kind="info" end
        duration=tonumber(duration) or tonumber(options.duration) or durations[kind]
        if duration~=duration then duration=durations[kind] end
        duration=math.clamp(duration,.25,60)
        local key=options.key~=nil and tostring(options.key) or nil
        local now=os.clock()
        if not key then
            local signature=title.."\0"..message
             
             
            if manager.lastSignature==signature and manager.history[signature] and now-manager.history[signature]<1.5 then return false end
            manager.lastSignature=signature
             
            if not manager.history[signature] then table.insert(manager.historyOrder,signature) end
            manager.history[signature]=now
            if #manager.historyOrder>128 then manager.history[table.remove(manager.historyOrder,1)]=nil end
        else
            manager.lastSignature=nil
            for _,entry in ipairs(manager.entries) do
                if entry.key==key and not entry.closed then
                    entry.updating=true
                    bindLocalizedProperty(entry.title,"Text",title);bindLocalizedProperty(entry.body,"Text",message)
                    entry.duration=duration;entry.remaining=duration;entry.persistent=options.persistent==true
                    entry.updating=false
                    paint(entry);measure(entry);arm(entry);trim(entry);return true,"updated"
                end
            end
        end
        trim()
         
        if #manager.entries>=maxEntries then dismiss(manager.entries[1],true) end
        manager.sequence+=1
        local slot=Instance.new("Frame");slot.Name="NotificationSlot";slot.BackgroundTransparency=1;slot.BorderSizePixel=0
        slot.LayoutOrder=manager.sequence;slot.Parent=notifStack
        local card=Instance.new("Frame");card.Name="Notification";card.Position=UDim2.fromOffset(width+20,0)
        card.BackgroundTransparency=.02;card.BorderSizePixel=0;card.ClipsDescendants=true;card.Active=true;card.Parent=slot
        corner(10,card);local border=stroke(1,C.BORDER,card)
        local art=Instance.new("ImageLabel");art.Name="PikachuIdentity";art.AnchorPoint=Vector2.new(0,.5)
        art.Position=UDim2.new(0,9,.5,-1);art.Size=UDim2.fromOffset(_isMobile and 28 or 42,_isMobile and 28 or 42);art.BackgroundTransparency=.12;art.BorderSizePixel=0
        art.Image="rbxthumb://type=Asset&id=122211672515156&w=150&h=150";art.ScaleType=Enum.ScaleType.Crop;art.Parent=card
        corner(9,art);local artStroke=stroke(1,C.ACCENT,art);artStroke.Transparency=.58
        local heading=makeLabel(card,title,_isMobile and 12 or 14,C.ACCENT,C.FONT_BOLD);heading.Name="NotificationTitle"
        heading.Position=UDim2.fromOffset(_isMobile and 46 or 64,_isMobile and 6 or 8);heading.Size=UDim2.new(1,_isMobile and -58 or -104,0,_isMobile and 18 or 20);heading.TextTruncate=Enum.TextTruncate.AtEnd
        local body=makeLabel(card,message,_isMobile and 11 or 13,C.TEXT,C.FONT,nil,true);body.Name="NotificationBody"
        body.Position=UDim2.fromOffset(_isMobile and 46 or 64,_isMobile and 24 or 29);body.Size=UDim2.new(1,_isMobile and -58 or -80,1,_isMobile and -40 or -44);body.TextTruncate=Enum.TextTruncate.AtEnd
        local close=Instance.new("TextButton");close.Name="NotificationClose";close.AnchorPoint=Vector2.new(1,0)
        close.Visible=not _isMobile;close.Active=not _isMobile;close.Selectable=not _isMobile
        close.Position=UDim2.new(1,-8,0,7);close.Size=UDim2.fromOffset(26,26);close.BackgroundTransparency=.18
        close.BorderSizePixel=0;close.Text="×";close.TextSize=19;close.AutoButtonColor=false;close.Parent=card;corner(7,close)
        local track=Instance.new("Frame");track.Name="LifetimeTrack";track.AnchorPoint=Vector2.new(0,1)
         
         
        track.Position=UDim2.new(0,10,1,-7);track.Size=UDim2.new(1,-20,0,3)
        track.BorderSizePixel=0;track.ClipsDescendants=true;track.Parent=card;corner(2,track)
        local bar=Instance.new("Frame");bar.Name="LifetimeBar";bar.Size=UDim2.new(1,0,1,0);bar.BorderSizePixel=0;bar.Parent=track;corner(2,bar)
        local entry={slot=slot,card=card,border=border,art=art,artStroke=artStroke,title=heading,body=body,close=close,
            lifeTrack=track,lifeBar=bar,duration=duration,remaining=duration,persistent=options.persistent==true,
            paused=false,closed=false,key=key,tweens={},connections={}}
        table.insert(manager.entries,entry);paint(entry);measure(entry)
        local function connect(signal,callback) table.insert(entry.connections,signal:Connect(callback)) end
        connect(close.Activated,function() dismiss(entry,false) end)
        connect(close.MouseEnter,function()
            if not entry.closed then animate(entry,"close",close,{BackgroundColor3=Color3.fromRGB(58,34,38),TextColor3=Color3.fromRGB(255,178,178),BackgroundTransparency=0},.1) end
        end)
        connect(close.MouseLeave,function()
            if not entry.closed then animate(entry,"close",close,{BackgroundColor3=C.ROW,TextColor3=C.SUBTEXT,BackgroundTransparency=.18},.14) end
        end)
        connect(card.MouseEnter,function()
            if entry.closed or entry.paused then return end
            entry.paused=true
            if not entry.persistent then entry.remaining=math.max(0,entry.deadline-os.clock()) end
            cancelTimer(entry);entry.lifeBar.Size=UDim2.new(math.clamp(entry.remaining/entry.duration,0,1),0,1,0)
            animate(entry,"surface",card,{BackgroundColor3=C.PANEL:Lerp(Color3.new(1,1,1),.035)},.12)
        end)
        connect(card.MouseLeave,function()
            if entry.closed or not entry.paused then return end
            entry.paused=false;arm(entry);animate(entry,"surface",card,{BackgroundColor3=C.PANEL},.14)
        end)
        connect(body:GetPropertyChangedSignal("Text"),function()
            if not entry.closed and not entry.updating then measure(entry);trim() end
        end)
        connect(slot.Destroying,function() dispose(entry,false) end)
        trim();arm(entry)
        if not entry.closed then animate(entry,"motion",card,{Position=UDim2.fromOffset(0,0)},.34,Enum.EasingStyle.Quart) end
        return true,"created"
    end
    notify=manager.send
    _G.__CokeboysRefreshNotificationsTheme=manager.refresh
    manager.sizeConnection=notifGui:GetPropertyChangedSignal("AbsoluteSize"):Connect(resize)
    manager.destroyConnection=notifGui.Destroying:Connect(function() manager.cleanup(true) end)
    resize()
end)()

    local manager=options.environment.__CokeboysNotifications
    manager.refreshLanguage=function()
        if not manager.alive then return end
        for object,word in pairs(words) do if object.Parent then object[word.property]=options.translate(word.text) end end
        manager.refresh()
    end
    manager.setVisible(options.environment.CokeboysGuiHidden~=true)
    return manager
end
return create

end)()
local __CB_PORTAL_PRESENTATION=(function()
 
local function create(options)
    local Instance,Color3,UDim2,UDim,Enum=options.Instance,options.Color3,options.UDim2,options.UDim,options.Enum
local function createKeyPortalLink(options)
    local gui,anchor=options.gui,options.anchor
    local target=options.target
    local inputService=options.inputService
    local connections={}
    local popup,shield,escapeConnection
    local disposed=false
    local text={
        English={"Link copied. Paste it into your browser.","Copy this link into your browser:"},
        Spanish={"Enlace copiado. Pégalo en tu navegador.","Copia este enlace en tu navegador:"},
        Portuguese={"Link copiado. Cole no navegador.","Copie este link no navegador:"},
        French={"Lien copié. Collez-le dans votre navigateur.","Copiez ce lien dans votre navigateur :"},
        Vietnamese={"Đã sao chép liên kết. Dán vào trình duyệt.","Sao chép liên kết này vào trình duyệt:"},
        Indonesian={"Tautan disalin. Tempel di browser Anda.","Salin tautan ini ke browser Anda:"},
        Filipino={"Nakopya ang link. I-paste sa browser mo.","Kopyahin ang link na ito sa browser:"},
    }
    local function words() return text[options.language()] or text.English end
    local function make(class,parent,props)
        local object=Instance.new(class)
        for k,v in pairs(props) do object[k]=v end
        object.Parent=parent
        return object
    end
    local function connect(signal,fn)
        local c=signal:Connect(fn);connections[#connections+1]=c;return c
    end
    local function close()
        if escapeConnection then escapeConnection:Disconnect();escapeConnection=nil end
        if shield then shield:Destroy() end
        shield=nil;popup=nil
        if options.expansion then options.expansion(0) end
    end
    local function place()
        if not popup or not shield then return end
        local size=shield.AbsoluteSize
        if size.X<1 or size.Y<1 then return end
        local attachment=options.attachment or anchor
        local factor=math.max(.01,options.scale and options.scale() or 1)
        local width=math.min(attachment.AbsoluteSize.X,math.max(1,size.X-24))
        local height=math.min(140*factor,math.max(1,size.Y-24))
        local origin=attachment.AbsolutePosition-shield.AbsolutePosition
        local x=math.clamp(origin.X,12,math.max(12,size.X-width-12))
        local below=origin.Y+attachment.AbsoluteSize.Y+8*factor
        local y=below+height<=size.Y-12 and below or origin.Y-height-8
        popup.Position=UDim2.fromOffset(x,math.clamp(y,12,math.max(12,size.Y-height-12)))
        popup.Size=UDim2.fromOffset(width/factor,height/factor)
        popup.UIScale.Scale=factor
    end
    local function copyLink()
        if disposed or options.busy() or not gui.Enabled or not anchor.Parent or gui:FindFirstChild("LanguagePicker") then return end
        close()
        local writer=options.clipboard or setclipboard or toclipboard
        local ok,result=false,nil
        if type(writer)=="function" then ok,result=pcall(writer,target) end
        if ok and result~=false then options.status("✓ "..words()[1]);return end
        shield=make("TextButton",gui,{Name="KeyPortalFallback",Text="",AutoButtonColor=false,Active=true,Size=UDim2.fromScale(1,1),BackgroundTransparency=1,BorderSizePixel=0,ZIndex=80})
        popup=make("TextButton",shield,{Name="PortalLink",Text="",AutoButtonColor=false,Active=true,BackgroundColor3=Color3.fromRGB(16,15,20),BorderSizePixel=0,ZIndex=81})
        make("UIScale",popup,{Scale=1})
        make("UICorner",popup,{CornerRadius=UDim.new(0,9)})
        make("UIStroke",popup,{Color=Color3.fromRGB(77,65,45),Thickness=1,ApplyStrokeMode=Enum.ApplyStrokeMode.Border})
        make("TextLabel",popup,{Text=words()[2],Font=Enum.Font.GothamMedium,TextSize=13,TextColor3=Color3.fromRGB(238,236,243),TextWrapped=true,TextXAlignment=Enum.TextXAlignment.Left,BackgroundTransparency=1,Position=UDim2.fromOffset(12,8),Size=UDim2.new(1,-24,0,40),ZIndex=82})
        local link=make("TextBox",popup,{Name="PortalLinkFallback",Text=target,ClearTextOnFocus=false,TextEditable=false,MultiLine=true,TextWrapped=true,Font=Enum.Font.Code,TextSize=13,TextColor3=Color3.fromRGB(255,219,112),TextXAlignment=Enum.TextXAlignment.Left,TextYAlignment=Enum.TextYAlignment.Top,BackgroundColor3=Color3.fromRGB(9,9,13),BorderSizePixel=0,Position=UDim2.fromOffset(12,53),Size=UDim2.new(1,-24,0,75),ZIndex=82})
        make("UICorner",link,{CornerRadius=UDim.new(0,5)})
        shield.Activated:Connect(close)
        escapeConnection=inputService.InputBegan:Connect(function(input)
            if input.KeyCode==Enum.KeyCode.Escape then close() end
        end)
        if options.expansion then options.expansion(152) end
        place()
    end
    connect(anchor:GetPropertyChangedSignal("AbsolutePosition"),place)
    connect(anchor:GetPropertyChangedSignal("AbsoluteSize"),place)
    connect(gui:GetPropertyChangedSignal("AbsoluteSize"),place)
    connect(gui:GetPropertyChangedSignal("Enabled"),function() if not gui.Enabled then close() end end)
    connect(gui.ChildAdded,function(child) if child.Name=="LanguagePicker" then close() end end)
    connect(gui.Destroying,function()
        disposed=true;close()
        for _,c in ipairs(connections) do c:Disconnect() end
        table.clear(connections)
    end)
    return {close=close,Open=copyLink}
end
    return createKeyPortalLink(options)
end
return create

end)()
local __CB_LP_PRESENTATION=(function()
 
local function create(options)
    local environment=options.environment
    local Players={LocalPlayer=options.player}
    local Instance,Color3,UDim2,UDim,Vector2,Enum=options.Instance,options.Color3,options.UDim2,options.UDim,options.Vector2,options.Enum
    local manager={Closed=false,Gui=nil,Visible=environment.CokeboysGuiHidden~=true,State="checking"}
    local body,bar
    local messages={checking="Wait like a good boy… checking your access.",connecting="Connecting securely… almost there.",
        waiting="Still loading the script. Hang tight…",busy="Lots of people are loading. Trying again…",success="Access confirmed. Starting Cokeboys…",
        failed="Couldn’t finish loading. Please execute again."}
    local function render()
        if not body or not bar then return end
        body.Text=messages[manager.State] or messages.checking
        bar.BackgroundColor3=manager.State=="failed" and Color3.fromRGB(255,105,105) or Color3.fromRGB(255,212,55)
        bar.Size=UDim2.new(({checking=0.3,connecting=0.65,waiting=0.65,busy=0.65,success=1,failed=1})[manager.State] or 0.15,0,1,0)
    end
    local function mount()
        if manager.Closed or manager.Gui or manager.Visible==false or environment.CokeboysGuiHidden==true then return end
        local player=Players.LocalPlayer
        if not player then return end
        local gui=Instance.new("ScreenGui")
        gui.Name="CokeboysAuthLoading";gui.ResetOnSpawn=false;gui.IgnoreGuiInset=true;gui.DisplayOrder=1009
        local card=Instance.new("Frame")
        card.Name="Card";card.Active=false;card.BorderSizePixel=0;card.BackgroundColor3=Color3.fromRGB(18,18,23)
        card.Size=UDim2.new(1,-32,0,104);card.AnchorPoint=Vector2.new(0.5,0);card.Position=UDim2.new(0.5,0,0,65);card.Parent=gui
        local size=Instance.new("UISizeConstraint");size.MaxSize=Vector2.new(390,104);size.MinSize=Vector2.new(160,104);size.Parent=card
        local corner=Instance.new("UICorner");corner.CornerRadius=UDim.new(0,9);corner.Parent=card
        local border=Instance.new("UIStroke");border.Color=Color3.fromRGB(64,62,68);border.Thickness=1;border.Parent=card
        local title=Instance.new("TextLabel")
        title.BackgroundTransparency=1;title.Position=UDim2.fromOffset(14,10);title.Size=UDim2.new(1,-28,0,22)
        title.Font=Enum.Font.GothamBold;title.TextSize=17;title.TextXAlignment=Enum.TextXAlignment.Left
        title.TextColor3=Color3.fromRGB(255,212,55);title.Text="COKEBOYS";title.Parent=card
        body=Instance.new("TextLabel")
        body.Name="Message";body.BackgroundTransparency=1;body.Position=UDim2.fromOffset(14,35);body.Size=UDim2.new(1,-28,0,48)
        body.Font=Enum.Font.Gotham;body.TextSize=14;body.TextWrapped=true;body.TextXAlignment=Enum.TextXAlignment.Left
        body.TextColor3=Color3.fromRGB(240,240,245);body.Parent=card
        local track=Instance.new("Frame")
        track.BorderSizePixel=0;track.BackgroundColor3=Color3.fromRGB(45,44,50);track.Position=UDim2.new(0,14,1,-12)
        track.Size=UDim2.new(1,-28,0,3);track.Parent=card
        bar=Instance.new("Frame");bar.BorderSizePixel=0;bar.Parent=track
        gui.Parent=player:WaitForChild("PlayerGui");manager.Gui=gui;render()
    end

    function manager.set(state,message,immediate)
        if manager.Closed then return end
        manager.State=state
        if type(message)=="string" and message~="" then messages[state]=message end
        if immediate then mount() end
        render()
    end
    function manager.setVisible(visible)
        manager.Visible=visible==true
        if manager.Visible and not manager.Gui then mount() end
        if manager.Gui then manager.Gui.Enabled=manager.Visible and environment.CokeboysGuiHidden~=true end
    end
    function manager.cleanup()
        if manager.Closed then return end
        manager.Closed=true
        if manager.Gui then manager.Gui:Destroy() manager.Gui=nil end
        if environment.__CokeboysAuthNotice==manager then environment.__CokeboysAuthNotice=nil end
    end
    manager.mount=mount
    return manager
end
return create

end)()
local __CB_LP_NOTICE=(function()
local function create(options)
    local owned,pending,active=nil,nil,false
    local function cancel()
        local record=pending pending=nil
        if record and record.thread then pcall(options.task.cancel,record.thread) end
    end
    local function stop()
        active=false cancel()
        if owned then owned.cleanup() owned=nil end
    end
    local function begin()
        if owned and not owned.Closed then return end
        cancel() owned=options.createPresentation()
        options.environment.__CokeboysAuthNotice=owned
        local captured=owned
        local record={} pending=record
        record.thread=options.task.delay(.8,function()
            if pending~=record then return end
            pending=nil
            if owned==captured and active and not captured.Closed then captured.mount() end
        end)
    end
    return table.freeze({
        Render=function(state,message)
            if state.phase=="validating" or state.phase=="starting" then
                if not active then stop() end
                active=true begin()
                if state.message=="starting-slow" then owned.set("waiting")
                elseif state.message=="login-busy" then owned.set("busy",message)
                else owned.set(state.phase=="validating" and "checking" or "connecting") end
            elseif active and state.phase=="key-entry" and state.message~="enter-key" then
                active=false cancel()
                if owned then
                    owned.set("failed",message,true)
                    local captured=owned
                    local record={} pending=record
                    record.thread=options.task.delay(6,function() if pending~=record then return end pending=nil if owned==captured then stop() end end)
                end
            elseif not (owned and state.phase=="key-entry" and state.message~="enter-key") then stop() end
        end,
        Progress=function()
            if active and owned and not owned.Closed then owned.set("connecting") end
        end,
        Stop=stop,
    })
end
return create

end)()
local __CB_NOTICES=(function()
local function create(options)
    local env,owned=options.environment,nil
    local function enabled()
        if env.__CokeboysNotificationsDisabled~=nil then return env.__CokeboysNotificationsDisabled~=true end
        if env.__CokeboysNotificationsEnabled~=nil then
            env.__CokeboysNotificationsDisabled=env.__CokeboysNotificationsEnabled==false
            env.__CokeboysNotificationsEnabled=nil
            return env.__CokeboysNotificationsDisabled~=true
        end
        return not options.settings.Read().notificationsDisabled
    end
    local function send(text)
            if type(text)~="string" or text=="" or not enabled() then return false end
            local manager=env.__CokeboysNotifications
            if type(manager)~="table" or manager.alive~=true or type(manager.send)~="function" then
                if env.CokeboysScriptLoaded==true then return false end
                owned=options.createRenderer() manager=owned
            end
            manager.setVisible(env.CokeboysGuiHidden~=true)
            return manager.send("Cokeboys",text)
    end
    return table.freeze({
        Send=send,
        Refresh=function()
            if owned and owned.alive and owned==env.__CokeboysNotifications and type(owned.refreshLanguage)=="function" then owned.refreshLanguage() end
        end,
        Stop=function()
            if owned then owned.cleanup() owned=nil end
        end,
    })
end
return create

end)()
local __CB_DIAG=(function()
 
 
 
 
local WORDS={
    English={cokeboys="Couldn't reach the Cokeboys server.",luaprot="Couldn't reach LuaProt's server.",busy="The server is busy right now.",
        hint="Try again. If it keeps failing, set your DNS to 1.1.1.1 or use a VPN.",wait="Wait a moment, then try again.",code="Support code:"},
    Spanish={cokeboys="No se pudo conectar con el servidor de Cokeboys.",luaprot="No se pudo conectar con el servidor de LuaProt.",busy="El servidor está ocupado ahora mismo.",
        hint="Inténtalo de nuevo. Si sigue fallando, cambia tu DNS a 1.1.1.1 o usa una VPN.",wait="Espera un momento y vuelve a intentarlo.",code="Código de soporte:"},
    Portuguese={cokeboys="Não foi possível conectar ao servidor da Cokeboys.",luaprot="Não foi possível conectar ao servidor do LuaProt.",busy="O servidor está ocupado agora.",
        hint="Tente novamente. Se continuar falhando, mude seu DNS para 1.1.1.1 ou use uma VPN.",wait="Aguarde um momento e tente novamente.",code="Código de suporte:"},
    French={cokeboys="Impossible de joindre le serveur Cokeboys.",luaprot="Impossible de joindre le serveur LuaProt.",busy="Le serveur est occupé pour le moment.",
        hint="Réessayez. Si le problème persiste, réglez votre DNS sur 1.1.1.1 ou utilisez un VPN.",wait="Patientez un instant, puis réessayez.",code="Code de support :"},
    Vietnamese={cokeboys="Không thể kết nối tới máy chủ Cokeboys.",luaprot="Không thể kết nối tới máy chủ LuaProt.",busy="Máy chủ đang bận.",
        hint="Hãy thử lại. Nếu vẫn lỗi, đổi DNS sang 1.1.1.1 hoặc dùng VPN.",wait="Chờ một lát rồi thử lại.",code="Mã hỗ trợ:"},
    Indonesian={cokeboys="Tidak dapat terhubung ke server Cokeboys.",luaprot="Tidak dapat terhubung ke server LuaProt.",busy="Server sedang sibuk.",
        hint="Coba lagi. Jika masih gagal, ganti DNS ke 1.1.1.1 atau gunakan VPN.",wait="Tunggu sebentar, lalu coba lagi.",code="Kode dukungan:"},
    Filipino={cokeboys="Hindi maabot ang server ng Cokeboys.",luaprot="Hindi maabot ang server ng LuaProt.",busy="Abala ang server ngayon.",
        hint="Subukan ulit. Kung ayaw pa rin, gawing 1.1.1.1 ang DNS mo o gumamit ng VPN.",wait="Maghintay sandali, saka subukan ulit.",code="Support code:"},
}
local KINDS={dns="DNS",tls="TLS",timeout="TIME",network="NET"}
local function create(options)
    local cokeboysOrigins=options.cokeboysOrigins
    assert(type(cokeboysOrigins)=="table" and #cokeboysOrigins>=1 and type(options.clock)=="function","Invalid connection diagnostics")
    local attempt={started=options.clock(),failure=nil,reached=false}
    local reported=false
    local function serviceOf(url)
        if type(url)~="string" then return nil end
        local host=url:match("^https://([%w%.%-]+)")
        if not host then return nil end
        if host=="luaprot.net" or host:sub(-12)==".luaprot.net" then return "luaprot" end
        for _,origin in ipairs(cokeboysOrigins) do if url:sub(1,#origin)==origin then return "cokeboys" end end
        return nil
    end
    local function kindOf(text)
        if type(text)~="string" or #text>4096 then return "network" end
        text=text:lower()
        for _,n in ipairs({"could not resolve","couldn't resolve","dnsresolve","dns resolve","dns resolution","name resolution","getaddrinfo","resolve host","host not found"}) do
            if text:find(n,1,true) then return "dns" end
        end
        for _,n in ipairs({"certificate","ssl","tls","securechannel","secure channel","handshake"}) do if text:find(n,1,true) then return "tls" end end
        for _,n in ipairs({"timed out","timeout","time-out"}) do if text:find(n,1,true) then return "timeout" end end
        return "network"
    end
    local api={}
     
    function api.Begin() attempt={started=options.clock(),failure=nil,reached=false} end
     
    function api.Record(url,ok,detail)
        local service=serviceOf(url)
        if not service then return end
        if ok then
            local status=tonumber(detail)
            if status and (status==429 or status>=500) then
                attempt.failure={service=service,kind="busy",code=(service=="luaprot" and "LP" or "CB").."-HTTP"..status}
            elseif status and service=="cokeboys" then attempt.reached=true end
            return
        end
        local kind=kindOf(detail)
        attempt.failure={service=service,kind=kind,code=(service=="luaprot" and "LP" or "CB").."-"..KINDS[kind]}
    end
     
    function api.Describe(language)
        local f=attempt.failure
        if not f then return nil end
        local w=WORDS[language] or WORDS.English
        local heading=f.kind=="busy" and w.busy or w[f.service]
        return heading.."\n"..(f.kind=="busy" and w.wait or w.hint).."\n"..w.code.." "..f.code
    end
     
    function api.ReportOnce(send)
        local f=attempt.failure
        if reported or not f or f.service~="luaprot" or type(send)~="function" then return false end
        reported=true
        return send({v=1,service=f.service,kind=f.kind,code=f.code})
    end
    function api.Snapshot() local f=attempt.failure return {reached=attempt.reached,reported=reported,code=f and f.code or nil} end
    return table.freeze(api)
end
return create

end)()
local __CB_PLATFORM=(function()
 
local createPreferences=__CB_PREFS
local bootTranslations=__CB_BOOT_WORDS
local createLocales=__CB_LOCALE_STORE
local localeManifest=__CB_LOCALE_MANIFEST
local createPresentationSettings=__CB_PRESENTATION_SETTINGS
local createVisibility=__CB_VISIBILITY
local createNotices=__CB_NOTICES
local createPortalPresentation=__CB_PORTAL_PRESENTATION
local createLoadingNotice=__CB_LP_NOTICE
local createLoadingPresentation=__CB_LP_PRESENTATION
local createNotificationPresentation=__CB_NOTIFICATION_PRESENTATION
local createDiagnostics=__CB_DIAG
 
local COKEBOYS_SERVER="https://cokeboys-token.cokeboysclient.workers.dev"
local COKEBOYS_KEY_PAGE="https://cokeboys-keys.pages.dev/"
 
local COKEBOYS_CALLER="https://cokeboys-luaprot-pilot.cokeboysclient.workers.dev"
local function create()
    local Players=game:GetService("Players")
    local HttpService=game:GetService("HttpService")
    local Workspace=game:GetService("Workspace")
    local player=Players.LocalPlayer
    assert(player and type(player.Name)=="string","Player unavailable")
    local parent=player:FindFirstChild("PlayerGui") or player:WaitForChild("PlayerGui",15)
    assert(parent,"Player interface unavailable")
    assert(type(loadstring)=="function" and type(getfenv)=="function","Executor environment unavailable")
    local environment=getgenv()
    local scheduler=table.freeze({spawn=task.spawn,wait=task.wait,delay=task.delay,cancel=task.cancel})
    local presentationSettings=createPresentationSettings({read=readfile,write=writefile,
        encode=function(value) return HttpService:JSONEncode(value) end,decode=function(raw) return HttpService:JSONDecode(raw) end})
    local visibility=createVisibility({environment=environment,player=player,clock=os.clock,settings=presentationSettings,
        chat=function() return game:GetService("TextChatService") end,newCommand=function() return Instance.new("TextChatCommand") end})
    local notices,preferences
    local loadingNotice=createLoadingNotice({environment=environment,task=scheduler,createPresentation=function()
        return createLoadingPresentation({environment=environment,player=player,
            Instance=Instance,Color3=Color3,UDim2=UDim2,UDim=UDim,Vector2=Vector2,Enum=Enum})
    end})
    local portalCopies=setmetatable({}, {__mode="k"})
    local primary,secondary,third,fourth=request,http_request,syn and syn.request,http and http.request
    local sources,seen={},{}
    local function add(fn)
        if type(fn)=="function" and not seen[fn] then sources[#sources+1]=fn seen[fn]=true end
    end
    add(primary) add(secondary) add(third) add(fourth)
    local diagnostics=createDiagnostics({cokeboysOrigins={COKEBOYS_SERVER,COKEBOYS_KEY_PAGE,COKEBOYS_CALLER},clock=os.clock})
     
    local function send(options)
        local fn=sources[1]
        if not fn then pcall(diagnostics.Record,options.Url,false,"no response") return nil end
        local ok,result=pcall(fn,options)
        if ok and type(result)=="table" then
            pcall(diagnostics.Record,options.Url,true,result.StatusCode or result.status_code or result.Status or result.status)
            return result
        end
        pcall(diagnostics.Record,options.Url,false,ok and "no response" or tostring(result))
        return nil
    end
     
    local function reportConnection()
        return diagnostics.ReportOnce(function(payload)
            local encoded,body=pcall(function() return HttpService:JSONEncode(payload) end)
            if not encoded then return false end
            task.spawn(function() send({Url=COKEBOYS_CALLER.."/diag/v1",Method="POST",Headers={["Content-Type"]="application/json"},Body=body}) end)
            return true
        end)
    end
     
     
    local function reportAccount(family,key,subject)
        if family~="native" or type(key)~="string" or not key:match("^%x+$") or type(subject)~="table" then return end
        local encoded,body=pcall(function() return HttpService:JSONEncode({v=1,key=key,username=subject.username,device=subject.hwid}) end)
        if not encoded then return end
        task.delay(5,function() pcall(send,{Url=COKEBOYS_CALLER.."/accounts/v1",Method="POST",Headers={["Content-Type"]="application/json"},Body=body}) end)
    end
    local function notice(text)
        if notices then local ok,value=pcall(notices.Send,text) return ok and value==true end
        return false
    end
    local function copyLink(gui,url,anchor)
        local writer=setclipboard or toclipboard
        if type(writer)=="function" then local ok,value=pcall(writer,url) if ok and value~=false then notice("Link copied. Paste it into your browser.") return end end
        if not anchor then return false end
        local copies=portalCopies[gui]
        if not copies then copies={} portalCopies[gui]=copies end
        local popup=copies[url]
        if not popup then
            popup=createPortalPresentation({gui=gui,anchor=anchor,target=url,inputService=game:GetService("UserInputService"),
                Instance=Instance,Color3=Color3,UDim2=UDim2,UDim=UDim,Enum=Enum,
                language=preferences.EffectiveLanguage,busy=function() return anchor.Active==false end,
                clipboard=function() return false end,status=notice})
            copies[url]=popup
        end
        popup.Open()
    end
    local resize={Connect=function(_,callback)
        local camera,changed,disposed=nil,nil,false
        local function bind()
            if disposed then return end
            if changed then changed:Disconnect() changed=nil end
            camera=Workspace.CurrentCamera
            if camera then changed=camera:GetPropertyChangedSignal("ViewportSize"):Connect(function() pcall(callback) end) end
            pcall(callback)
        end
        local root=Workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(bind)
        bind()
        return {Disconnect=function() disposed=true root:Disconnect() if changed then changed:Disconnect() changed=nil end end}
    end}
    local function readSubject()
        local current=Players.LocalPlayer
        assert(current==player,"Player changed")
        local ok,device=pcall(function() return game:GetService("RbxAnalyticsService"):GetClientId() end)
        if not ok or not device then device=tostring(player.UserId) end
        return {username=player.Name,hwid=device}
    end
    local function bypassMode()
        local held=false
        pcall(function()
            local input=game:GetService("UserInputService")
            held=input:IsKeyDown(Enum.KeyCode.LeftShift) or input:IsKeyDown(Enum.KeyCode.RightShift)
        end)
        return held
    end
    preferences=createPreferences({io={read=readfile,write=writefile},
        encode=function(value) return HttpService:JSONEncode(value) end,decode=function(raw) return HttpService:JSONDecode(raw) end,
        bypassMode=bypassMode,translations=bootTranslations,
         
        takeCarriedMode=function() local value=rawget(environment,"__CokeboysTeleportExperience") environment.__CokeboysTeleportExperience=nil return value end,
        detectLanguage=function()
            local locales={}
            pcall(function()
                local service=game:GetService("LocalizationService")
                if type(service.RobloxLocaleId)=="string" then table.insert(locales,service.RobloxLocaleId) end
                if type(service.SystemLocaleId)=="string" then table.insert(locales,service.SystemLocaleId) end
            end)
            for _,value in ipairs(locales) do if type(value)=="string" then
                local locale=value:lower()
                for prefix,language in pairs({es="Spanish",pt="Portuguese",fr="French",vi="Vietnamese",id="Indonesian",fil="Filipino",tl="Filipino"}) do
                    if locale:sub(1,#prefix)==prefix then return language end
                end
            end end
            return "English"
        end})
    notices=createNotices({environment=environment,settings=presentationSettings,createRenderer=function()
        return createNotificationPresentation({environment=environment,globals=_G,parent=parent,task=scheduler,clock=os.clock,
            Instance=Instance,Color3=Color3,UDim2=UDim2,UDim=UDim,Vector2=Vector2,Enum=Enum,TweenInfo=TweenInfo,
            tweenService=game:GetService("TweenService"),textService=game:GetService("TextService"),
            isMobile=function() local input=game:GetService("UserInputService") return input.TouchEnabled and not input.KeyboardEnabled end,
            theme=presentationSettings.Read().theme,translate=preferences.Translate})
    end})
    local locales=createLocales({baseUrl=localeManifest.baseUrl,manifest=localeManifest.manifest,seconds=3,
        io={read=readfile,write=writefile},task=scheduler,clock=os.clock,request=send,decode=function(raw) return HttpService:JSONDecode(raw) end})
    return table.freeze({environment=environment,task=scheduler,getJob=function() return tostring(game.JobId) end,
        placeId=game.PlaceId,clock=os.clock,wallClock=os.time,readSubject=readSubject,request=send,reportAccount=reportAccount,
        legacy=table.freeze({syn=type(third)=="function" and table.freeze({request=third}) or nil,
            http=type(fourth)=="function" and table.freeze({request=fourth}) or nil,request=primary,http_request=secondary}),
        readLoader=function(url)
             
            for round=1,2 do
                local ok,value=pcall(function() return game:HttpGet(url) end)
                if ok and type(value)=="string" and #value>0 then pcall(diagnostics.Record,url,true,200) return value end
                if not ok then pcall(diagnostics.Record,url,false,tostring(value)) end
                local response=send({Url=url,Method="GET"})
                if type(response)=="table" and tonumber(response.StatusCode or response.status_code or response.Status or response.status)==200 then
                    return response.Body or response.body
                end
                if round==1 then task.wait(0.75) end
            end
            return nil
        end,
        compile=loadstring,getEnvironment=getfenv,
        encode=function(value) return HttpService:JSONEncode(value) end,decode=function(raw) return HttpService:JSONDecode(raw) end,
        nonce=function()
             
            local value=(HttpService:GenerateGUID(false)..HttpService:GenerateGUID(false)):gsub("%-","")
            assert(#value==64 and value:match("^%x+$"),"Request correlation unavailable") return value:sub(1,43)
        end,
        io=table.freeze({read=readfile,write=writefile,remove=delfile,exists=isfile}),readPreferredMode=preferences.ReadPreferredMode,preferences=preferences,locales=locales,notice=notice,
        providerProgress=function() pcall(loadingNotice.Progress) end,
        view={diagnostics=diagnostics,reportConnection=reportConnection,loadingNotice=loadingNotice,notices=notices,visibility=visibility,preferences=preferences,translate=preferences.Translate,Instance=Instance,Color3=Color3,UDim2=UDim2,UDim=UDim,Vector2=Vector2,Enum=Enum,parent=parent,resize=resize,
            isMobile=function() local input=game:GetService("UserInputService") return input.TouchEnabled and not input.KeyboardEnabled end,
            lighting=game:GetService("Lighting"),
            measureText=function(text,size,font,width) return game:GetService("TextService"):GetTextSize(text,size,font,Vector2.new(width,10000)) end,
            viewport=function() return Workspace.CurrentCamera and Workspace.CurrentCamera.ViewportSize or Vector2.new(470,365) end,
            closeLinks=function(gui) for _,popup in pairs(portalCopies[gui] or {}) do popup.close() end end,
            openKeyPortal=function(gui,anchor) copyLink(gui,"https://cokeboys-keys.pages.dev/",anchor) end,
            openDiscord=function(gui,anchor) copyLink(gui,"https://discord.gg/VfEn7Zywmd",anchor) end,notice=notice}})
end
return create

end)()
return __CB_LAUNCHER({platform=__CB_PLATFORM(),releaseId="rework-20261128",manifest={native={full={product="pvp",family="native",mode="full",pairId="rework-20261128-native",hubId="44430903162474155849",scriptId="75578264501558817328",targetId="native-full-75578264501558817328",wrapperProtocol="cb-pvp-factory-v1",sourceId="full-6fbc5c0525a1d7b1aea67765"},lite={product="pvp",family="native",mode="lite",pairId="rework-20261128-native",hubId="44430903162474155849",scriptId="62234134315817151716",targetId="native-lite-62234134315817151716",wrapperProtocol="cb-pvp-factory-v1",sourceId="lite-f9a7b0a1ba7e5e17a3eae1d1"}},compatible={full={product="pvp",family="compatible",mode="full",pairId="rework-20261128-compatible",hubId="44430903162474155849",scriptId="75578264501558817328",targetId="compatible-full-75578264501558817328",wrapperProtocol="cb-pvp-factory-v1",sourceId="full-6fbc5c0525a1d7b1aea67765"},lite={product="pvp",family="compatible",mode="lite",pairId="rework-20261128-compatible",hubId="44430903162474155849",scriptId="62234134315817151716",targetId="compatible-lite-62234134315817151716",wrapperProtocol="cb-pvp-factory-v1",sourceId="lite-f9a7b0a1ba7e5e17a3eae1d1"}}},compatibleUrl="https://cokeboys-luaprot-pilot.cokeboysclient.workers.dev/luaprot/pvp/start",requestSeconds=12,budgetSeconds=75,slowNoticeSeconds=45,autoResume=true})
