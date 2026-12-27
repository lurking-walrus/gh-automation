// Stands in for a production build in the render-smoke self-test.
import { mkdirSync, writeFileSync } from "node:fs";

mkdirSync("out", { recursive: true });
writeFileSync("out/index.html", `<h1>${process.env.NEXT_PUBLIC_APP_URL}</h1>`);
