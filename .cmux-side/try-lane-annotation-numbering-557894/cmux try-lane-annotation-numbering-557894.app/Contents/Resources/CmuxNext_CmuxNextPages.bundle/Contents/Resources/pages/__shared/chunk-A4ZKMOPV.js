function e(n,o){let t=Math.min(Math.max(o,0),n.length),s=n.charCodeAt(t-1),c=n.charCodeAt(t),r=s>=55296&&s<=56319&&c>=56320&&c<=57343;return n.slice(0,r?t-1:t)}export{e as a};
