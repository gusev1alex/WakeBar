#!/usr/bin/env python3
"""Generate a compact vector-style WakeBar app icon with standard-library PNG."""
import math, struct, zlib, pathlib
N=1024

def smooth(x): return max(0.0, min(1.0, x))
def mask(d): return smooth(0.5-d)
def mix(a,b,t):return tuple(round(x+(y-x)*t) for x,y in zip(a,b))
def over(a,b,t):return mix(a,b,smooth(t))
def rr(x,y,w,h,r):
    qx=abs(x)-w+r; qy=abs(y)-h+r
    return math.hypot(max(qx,0),max(qy,0))+min(max(qx,qy),0)-r
rows=[]
for j in range(N):
    row=bytearray([0]); y=j+.5-512
    for i in range(N):
        x=i+.5-512
        d=rr(x,y,454,454,234)
        alpha=round(255*mask(d))
        if alpha==0:
            row.extend((0,0,0,0));continue
        t=smooth((x+y+800)/1600)
        color=mix((28,51,82),(12,17,32),t)
        # restrained glass highlight and inner border
        glow=smooth(1-math.hypot(x+235,y+330)/720)*.32
        color=over(color,(89,135,182),glow)
        color=over(color,(155,182,214),.32*mask(abs(d+5)-2))
        # opposing offset circles: moon crescent
        outer=math.hypot(x+27,y-5)-260
        inner=math.hypot(x-108,y+97)-223
        moon=mask(max(outer,-inner))
        mooncolor=mix((252,252,239),(164,205,252),smooth((y+210)/460))
        color=over(color,mooncolor,moon)
        # tiny spark at the top-right, like a wake indicator
        sx=x-185;sy=y+183
        star=(abs(sx)/22)**.55+(abs(sy)/39)**.55-1
        color=over(color,(219,238,255),smooth(.5-star*20))
        row.extend((*color,alpha))
    rows.append(row)
def chunk(kind,data): return struct.pack('!I',len(data))+kind+data+struct.pack('!I', zlib.crc32(kind+data)&0xffffffff)
out=pathlib.Path(__file__).with_name('WakeBar.png')
out.write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('!2I5B',N,N,8,6,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(rows),9))+chunk(b'IEND',b''))
print(out)
