"""Generate a silent, uncompressed 8s BGR AVI without shipping test data."""
from struct import pack
import sys

def chunk(name, data):
    return name + pack("<I",len(data)) + data + b"\0"*(len(data)%2)

width, height, rate, frames = 96, 64, 12, 96
size = width * height * 3
main = pack("<14I",1000000//rate,size*rate,0,16,frames,0,1,size,width,height,0,0,0,0)
stream = pack("<4s4sIHH8I4h",b"vids",b"DIB ",0,0,0,0,1,rate,0,frames,size,0xffffffff,0,0,0,width,height)
fmt = pack("<IiiHHIIiiII",40,width,height,1,24,0,size,0,0,0,0)
header=chunk(b"LIST",b"hdrl"+chunk(b"avih",main)+chunk(b"LIST",b"strl"+chunk(b"strh",stream)+chunk(b"strf",fmt)))
data = bytearray(b"movi")
idx = bytearray()
for n in range(frames):
    idx += pack("<4sIII", b"00db",16,len(data),size)
    data += chunk(b"00db", bytes((n*2,123,255-n*2))*(width*height))
with open(sys.argv[1],"wb") as out:
    out.write(chunk(b"RIFF",b"AVI "+header+chunk(b"LIST",data)+chunk(b"idx1",idx)))
