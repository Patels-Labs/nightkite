#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Takes the README's screenshot: scripts/demo/screenshot.py build/Nightkite.app [docs/screenshot.png]

A copy of the app with its own ID, in a stand-in home under build/demo, so your settings and sessions aren't touched.
The project is made up, and a script plays Claude: one session asks to run a command, one works, one is done. The
copy comes to the front for a moment, for its buttons' colours.
"""
import json,os,re,shutil,socket,struct,subprocess,sys,time
ROOT=os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
H=ROOT+'/build/demo/shot'; APP=os.path.abspath(sys.argv[1]); B='com.heetpatel.nightkite.screenshot'
OUT=os.path.abspath(sys.argv[2] if len(sys.argv)>2 else ROOT+'/docs/screenshot.png')
shutil.rmtree(H,ignore_errors=True); L=H+'/Library/Application Support/Nightkite'; R=H+'/code/atlas-api'
for d in (L,H+'/.claude/projects',R+'/app/controllers',R+'/app/exports',R+'/test/exports',R+'/config',H+'/code/storefront'): os.makedirs(d)
w=lambda p,t: open(R+'/'+p,'w').write(t)
ctrl='''class ReportsController < ApplicationController
  def index
    @reports = Report.recent
    respond_to do |format|
      format.html
%s    end
  end
end
'''
w('app/controllers/reports_controller.rb',ctrl%''); w('config/routes.rb','Rails.application.routes.draw do\n  resources :reports\nend\n'); w('README.md','# Atlas API\n'); w('Gemfile','gem "rails"\n')
git=lambda *a: subprocess.run(['git','-c','user.name=Demo','-c','user.email=demo@example.com',*a],cwd=R,check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
git('init','-b','main'); git('add','.'); git('commit','-m','Atlas'); git('checkout','-b','feat/csv-export')
csv='class ReportsCsv\n  BATCH = 500\n\n  def initialize(scope) = @scope = scope\n\n  def each\n    yield CSV.generate_line(HEADERS)\n    @scope.find_each(batch_size: BATCH) { |r| yield CSV.generate_line(row(r)) }\n  end\nend\n'
w('app/exports/reports_csv.rb',csv); w('test/exports/reports_csv_test.rb','class ReportsCsvTest < ActiveSupport::TestCase\n  test "streams in batches" do\n  end\nend\n')
w('app/controllers/reports_controller.rb',ctrl%'      format.csv { stream_csv ReportsCsv.new(Report.recent) }\n')
json.dump({"projects":{H+'/code':{"hasTrustDialogAccepted":True}}},open(H+'/.claude/.claude.json','w'))
fake=H+'/claude'; open(fake,'w').write('''#!/usr/bin/python3 -u
import sys,json,time
R=%r; n=0
def out(o): print(json.dumps(o),flush=True)
def use(name,inp,res):
    global n; n+=1
    out({"type":"assistant","message":{"model":"claude-opus-5-5","content":[{"type":"tool_use","id":f"t{n}","name":name,"input":inp}]}})
    if res is not None: out({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":f"t{n}","content":res}]}})
def say(t): out({"type":"assistant","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":t}]}})
M=[("default","claude-opus-5-5","Default"),("opus","claude-opus-5-5","Opus 5.5"),("sonnet","claude-sonnet-5-5","Sonnet 5.5")]
for l in sys.stdin:
    if '"initialize"' in l:
        out({"type":"control_response","response":{"subtype":"success","request_id":"nightkite-init","response":{"models":[{"value":v,"resolvedModel":r,"displayName":d,"supportedEffortLevels":["low","medium","high"],"supportsAutoMode":True} for v,r,d in M],"commands":[]}}}); continue
    if '"type":"user"' not in l.replace(' ',''): continue
    out({"type":"system","subtype":"init","model":"claude-opus-5-5","permissionMode":"default"})
    now=int(time.time())
    out({"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.42,"resetsAt":now+9000},"seven_day":{"utilization":0.18,"resetsAt":now+300000}}}})
    if "CSV" in l:
        use("Read",{"file_path":R+"/app/controllers/reports_controller.rb"},"1\\n2\\n3")
        use("Grep",{"pattern":"def index"},"Found 3 files")
        say("The page loads every report at once, so the export streams rows in batches of 500. Memory stays flat however long the report is.")
        use("Write",{"file_path":R+"/app/exports/reports_csv.rb","content":%r},"File created")
        use("Edit",{"file_path":R+"/app/controllers/reports_controller.rb","old_string":"      format.html","new_string":"      format.html\\n      format.csv { stream_csv ReportsCsv.new(Report.recent) }"},"Edited")
        use("Write",{"file_path":R+"/test/exports/reports_csv_test.rb","content":"class ReportsCsvTest\\nend"},"File created")
        say("That's the export, the route to it and a test. I'd like to run the tests before I call it done.")
        n+=1; out({"type":"assistant","message":{"model":"claude-opus-5-5","content":[{"type":"tool_use","id":f"t{n}","name":"Bash","input":{"command":"bin/rails test test/exports"}}]}})
        out({"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"bin/rails test test/exports"}}})
    elif "flaky" in l: use("Bash",{"command":"bin/rails test test/models"},None)
    else:
        say("Done: the colours come from one set of tokens now."); out({"type":"result","subtype":"success","is_error":False,"num_turns":1,"duration_ms":72500})
''' % (R,csv)); os.chmod(fake,0o755)
json.dump({"folders":[{"id":1,"path":os.path.realpath(R),"name":"atlas-api"},{"id":2,"path":os.path.realpath(H+'/code/storefront'),"name":"storefront"}],"sessions":[],"archive_after":0,"agent_paths":{"claude":fake},"next_folder":3},open(L+'/nightd.json','w'))
C=H+'/Nightkite.app'; subprocess.run(['cp','-R',APP,C],check=True)
subprocess.run(['/usr/libexec/PlistBuddy','-c','Set :CFBundleIdentifier '+B,C+'/Contents/Info.plist'],check=True)
for x in (C+'/Contents/Helpers/nightd',C): subprocess.run(['codesign','--force','--sign','-',x],check=True,stderr=subprocess.DEVNULL)
env=dict(os.environ,NIGHTKITE_HOME=H,CLAUDE_CONFIG_DIR=H+'/.claude',NIGHTKITE_INTRO='0'); SOCK=L+'/nightd.sock'
d=subprocess.Popen([C+'/Contents/Helpers/nightd','--socket',SOCK],env=env,stderr=subprocess.DEVNULL)
try:
    end=time.time()+10
    while True:
        try: s=socket.socket(socket.AF_UNIX); s.connect(SOCK); break
        except OSError:
            if time.time()>end: raise
            time.sleep(.05)
    buf=b''; rid=0
    def ask(o):
        global buf,rid; rid+=1; b=json.dumps(dict(o,req=rid)).encode(); s.sendall(struct.pack('<IBI',len(b),0,0)+b); s.settimeout(20)
        while True:
            while len(buf)>=9 and len(buf)>=9+struct.unpack('<I',buf[:4])[0]:
                n=struct.unpack('<I',buf[:4])[0]; k,m=buf[4],buf[9:9+n]; buf=buf[9+n:]
                if k==0:
                    m=json.loads(m)
                    if m.get('req')==rid: return m
            got=s.recv(65536)
            if not got: sys.exit('the core stopped')
            buf+=got
    ask({"type":"hello","version":int(re.search(r"PROTOCOL_VERSION: u32 = (\d+)",open(ROOT+"/core/night-proto/src/lib.rs").read())[1])})
    ids=[]
    for f,p in [(2,"Dark mode for the product page"),(1,"Fix the flaky upload test"),(1,"Add CSV export to the reports page")]:
        r=ask({"type":"newSession","folder":f,"agent":"claude","prompt":p,"chat":True,"cols":100,"rows":30}); assert r['type']=='sessionChanged',r; ids.append(r['session']['id'])
    want=['idle','working','needsYou']; end=time.time()+20
    while True:
        st={x['id']:x['state'] for x in ask({"type":"subscribe"})['sessions']}; got=[st[i] for i in ids]
        if got==want: break
        if time.time()>end: sys.exit(f'states {got}')
        time.sleep(.1)
    subprocess.run(['defaults','delete',B],stderr=subprocess.DEVNULL); subprocess.run(['defaults','write',B,'welcomed','-bool','true'])
    subprocess.run(['defaults','write',B,'workspace:'+SOCK,'-dict','tabs',f'("{ids[2]}","{ids[1]}")','selected',ids[2],'folder','1','query',''],check=True)
    shot=subprocess.run([C+'/Contents/MacOS/Nightkite','--snapshot',H+'/shot.png','--snapshot-after','4','--snapshot-appearance','dark','--snapshot-active'],env=env,timeout=60,check=True,stdout=subprocess.PIPE)
    if os.path.exists(H+'/shot.png.err') or b'drawn' in shot.stdout: sys.exit('no real capture: is Screen Recording allowed?')
    if struct.unpack('>I',open(H+'/shot.png','rb').read(20)[16:])[0]<2000: sys.exit('taken on a display that is not Retina: make the Mac\'s own the main one')
    shutil.move(H+'/shot.png',OUT)
finally:
    d.kill(); d.wait(); subprocess.run(['defaults','delete',B],stderr=subprocess.DEVNULL); shutil.rmtree(H,ignore_errors=True)
