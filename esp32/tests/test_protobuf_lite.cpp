// Host-side test for protobuf_lite.h (run by CI with address/UB sanitizers):
//   g++ -std=c++17 -fsanitize=address,undefined -I esp32/meshbridge_esp32 esp32/tests/test_protobuf_lite.cpp && ./a.out
#include "protobuf_lite.h"
#include <cstdio>
#include <cassert>
int main(){
  uint8_t data[64], pkt[128];
  PbWriter d(data,sizeof data); d.uvarint(1,1); d.bytes(2,(const uint8_t*)"hi",2);
  PbWriter m(pkt,sizeof pkt); m.fixed32(1,0x1234); m.fixed32(2,0xFFFFFFFF); m.uvarint(3,2); m.bytes(4,data,d.len); m.uvarint(9,3);
  assert(d.ok && m.ok);
  const uint8_t *p=pkt,*end=pkt+m.len; PbField f; uint32_t from=0,to=0,ch=0; bool txt=false;
  while(pbNext(p,end,f)){ if(f.num==1)from=f.val; if(f.num==2)to=f.val; if(f.num==3)ch=f.val;
    if(f.num==4){const uint8_t*q=f.data,*qe=f.data+f.len;PbField g;while(pbNext(q,qe,g)) if(g.num==2&&g.len==2&&!memcmp(g.data,"hi",2))txt=true;}}
  assert(from==0x1234 && to==0xFFFFFFFF && ch==2 && txt);
  // malformed: length beyond buffer must be rejected
  uint8_t bad[]={0x22,0x7F,0x01}; p=bad; end=bad+3; assert(!pbNext(p,end,f));
  uint8_t trunc[]={0x08,0xFF}; p=trunc; end=trunc+2; assert(!pbNext(p,end,f));
  // writer overflow flagged
  uint8_t tiny[3]; PbWriter w(tiny,3); w.bytes(2,(const uint8_t*)"hello",5); assert(!w.ok);
  puts("pb ok"); }
