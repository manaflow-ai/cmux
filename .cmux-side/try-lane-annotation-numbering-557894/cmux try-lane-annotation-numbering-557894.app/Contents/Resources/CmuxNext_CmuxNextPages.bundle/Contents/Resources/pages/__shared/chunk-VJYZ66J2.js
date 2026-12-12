var i=new WeakMap;function a(t,n=document){let e=i.get(n)??new Set;return i.set(n,e),e.add(t),()=>{e.delete(t)}}export{a};
