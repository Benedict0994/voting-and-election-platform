const fs = require("fs");
const path = require("path");

const directory = path.join(__dirname, "supabase");

const files = fs
  .readdirSync(directory)
  .filter((file) => /^phase\d+_.*\.sql$/i.test(file))
  .sort((a, b) => {
    const phaseA = Number(a.match(/^phase(\d+)/i)[1]);
    const phaseB = Number(b.match(/^phase(\d+)/i)[1]);
    return phaseA - phaseB;
  });

const phases = files.map((file) => Number(file.match(/^phase(\d+)/i)[1]));

for (let phase = 1; phase <= 65; phase++) {
  if (phases.filter((p) => p === phase).length !== 1) {
    throw new Error(`Missing or duplicate migration: Phase ${phase}`);
  }
}

const sections = [
  "-- AWARDVOTE DATABASE MIGRATION",
  "-- Branch: ui/award-voting-v2",
  "-- REVIEW REQUIRED BEFORE EXECUTION",
  "-- Existing database upgrade",
  "-- Generated: " + new Date().toISOString(),
];

const review = [];

for (const file of files) {
  const sql = fs.readFileSync(path.join(directory, file), "utf8");

  sections.push(
    "\n-- ========================================",
    "-- " + file,
    "-- ========================================\n",
    sql,
  );

  sql.split(/\r?\n/).forEach((line, index) => {
    if (
      /\b(drop|truncate|delete|update|grant|revoke|policy|security\s+definer|disable\s+row\s+level\s+security|commit|rollback)\b/i.test(
        line,
      )
    ) {
      review.push(`${file}:${index + 1}: ${line.trim()}`);
    }
  });

  console.log("Included:", file);
}

fs.writeFileSync(
  path.join(directory, "full_migration_review.sql"),
  sections.join("\n"),
  "utf8",
);

fs.writeFileSync(
  path.join(directory, "migration_review.txt"),
  review.join("\n"),
  "utf8",
);

console.log("\nMigration files included:", files.length);
console.log("SQL bundle: full_migration_review.sql");
console.log("Review report: migration_review.txt");
console.log("Review both files before executing SQL.");
