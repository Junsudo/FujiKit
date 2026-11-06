import socket,struct,sys,threading,time,pickle,collections
ip=sys.argv[1]; dur=float(sys.argv[2])
cmd,data,resp,sd=pickle.load(open(sys.argv[3],'rb'))
ack=bytes.fromhex(open(sys.argv[4]).read().strip())
store={}; R={}
for t,(op,x) in cmd.items():
    p=x[:4]; k=(op,p)
    if t in data: store.setdefault(k,data[t])
    if t in resp: R.setdefault(k,resp[t])
log=open(sys.argv[5],'w'); end=time.time()+dur
def L(*a): print(*a,file=log,flush=True)
missing=collections.Counter(); seen=collections.Counter()
def frame(t,c,tid,p=b''): return struct.pack('<IHHI',12+len(p),t,c,tid)+p
def rd(c,n):
    b=b''
    while len(b)<n:
        d=c.recv(n-len(b))
        if not d: raise EOError
        b+=d
    return b
class EOError(Exception): pass
def camera():
    s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind((ip,15740)); s.listen(5); s.settimeout(0.5)
    while time.time()<end:
        try: c,a=s.accept()
        except socket.timeout: continue
        threading.Thread(target=serve,args=(c,),daemon=True).start()
def serve(c):
    c.settimeout(20)
    try:
        h=rd(c,4); l=struct.unpack('<I',h)[0]; rd(c,l-4); c.sendall(ack); L('init ok')
        pendingset=None
        while True:
            l=struct.unpack('<I',rd(c,4))[0]; b=rd(c,l-4)
            t,op,tid=struct.unpack('<HHI',b[:8]); pay=b[8:]
            if t==1:
                seen[(op,pay[:4])]+=1
                k=(op,pay[:4])
                if op==0x1016: pendingset=k; continue
                if k in store: c.sendall(frame(2,op,tid,store[k]))
                r=R.get(k)
                if r is None:
                    missing[(op,pay[:4].hex())]+=1
                    if missing[(op,pay[:4].hex())]==1: L('MISSING op %04X param %s'%(op,pay[:8].hex()))
                    r=0x2002 if op in(0x1014,0x1015) else 0x2001
                c.sendall(frame(3,r,tid))
            elif t==2 and pendingset:
                prop=pendingset[1]
                store[(0x1015,prop)]=pay
                L('SET %s = %s'%(prop[::-1].hex(),pay[:8].hex()))
                c.sendall(frame(3,0x2001,tid)); pendingset=None
    except Exception as e: L('session ended',type(e).__name__,e)
    c.close()
threading.Thread(target=camera,daemon=True).start()
m=f"NOTIFY * HTTP/1.1\r\nDSC: {ip}\r\nCAMERANAME: GFX100RF\r\nDSCPORT: 15740\r\nMX: 7\r\nSERVICE: PCSS/1.0\r\n".encode()
while time.time()<end:
    try:
        c=socket.create_connection((ip,51560),timeout=1); c.settimeout(2.5); c.sendall(m); r=c.recv(100); L('notify',r[:20]); c.close(); break
    except OSError: time.sleep(0.2)
time.sleep(max(0,end-time.time()))
L('missing total',len(missing))
