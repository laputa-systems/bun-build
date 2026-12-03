import { Database } from "bun:sqlite";
const db = new Database(":memory:");
db.run("create table t (v text)");
db.run("insert into t values (?)", ["sqlite ok"]);
console.log((db.query("select v from t").get() as { v: string }).v);
