title: Chief connects to its inbox on startup
category: fixed
docs: https://cmux.com/docs/next/home-and-chief

Chief could incorrectly report that the bundled cmux command needed an update and leave its inbox disconnected. Startup now reads the command's full response as it arrives.
