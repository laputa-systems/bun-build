const addon = require(process.env.QUALIFY_ADDON!);
console.log(`napi ${addon.hello()}`);
