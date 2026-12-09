//! Accuracy on a chat's `#N` mentions (the PR's numbers): reads cases, one JSON-free line each:
//! `truth \t before \t number \t candidate\x1f... \t sentence`, and documents
//! `doc \t repository \t number \t words`, from stdin; prints the choice per case and timings.
use cmux_reference_rank::Index;
use std::io::Read;

fn main() {
    let mut input = String::new();
    std::io::stdin().read_to_string(&mut input).unwrap();
    let mut index = Index::new();
    let mut cases = Vec::new();
    for line in input.lines() {
        let parts: Vec<&str> = line.splitn(6, '\t').collect();
        if parts[0] == "doc" {
            index.put(parts[1], parts[2].parse().unwrap(), parts.get(3).copied().unwrap_or(""));
        } else {
            cases.push(parts);
        }
    }
    let start = std::time::Instant::now();
    let mut answers = Vec::new();
    for case in &cases {
        let candidates: Vec<&str> = case[3].split('\x1f').filter(|c| !c.is_empty()).collect();
        answers.push(index.rank(case[4], case[2].parse().unwrap(), &candidates));
    }
    let elapsed = start.elapsed();
    for (case, ranked) in cases.iter().zip(&answers) {
        let pick = ranked.first().map(|r| r.repository.as_str()).unwrap_or("");
        let scores: Vec<String> =
            ranked.iter().map(|r| format!("{}={:.2}", r.repository, r.score)).collect();
        println!("{}\t{}\t{}", case[0], pick, scores.join(","));
    }
    eprintln!(
        "{} rankings in {:?} ({:?} each)",
        cases.len(),
        elapsed,
        elapsed / cases.len().max(1) as u32
    );
}
