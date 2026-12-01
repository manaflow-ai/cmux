fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--version" || a == "-V") {
        println!("cmux-mobile-host 0.1.0 (retired)");
        return;
    }
    if args.iter().any(|a| a == "--help" || a == "-h") {
        println!("cmux-mobile-host: retired on this branch; pair iPhone directly via cmux agent-server (Pair iPhone...).");
        return;
    }
    eprintln!("cmux-mobile-host is retired on this branch; use direct agent-server pairing (Pair iPhone...).");
    std::process::exit(1);
}
