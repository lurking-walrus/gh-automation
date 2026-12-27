// Stands in for an app's smoke script: fails on a blank or missing page.
import { readFileSync } from "node:fs";

const page = readFileSync("out/index.html", "utf8");
if (!page.includes("http://localhost:3000")) throw new Error("blank page");
console.log("smoke passed");
