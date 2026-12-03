const date = new Date(Date.UTC(2026, 0, 2, 12));
const german = new Intl.DateTimeFormat("de-DE", { dateStyle: "long", timeZone: "UTC" }).format(date);
const yen = new Intl.NumberFormat("ja-JP", { style: "currency", currency: "JPY" }).format(1234);
const collated = ["ä", "z", "a"].sort(new Intl.Collator("sv").compare).join("");
const ok = german === "2. Januar 2026" && /^[¥￥]1,234$/.test(yen) && collated === "azä";
console.log(ok ? "intl ok" : `intl broken: ${german} | ${yen} | ${collated}`);
