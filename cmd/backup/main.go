package main

import (
	"context"
	"flag"
	"fmt"
	"libseat/backend/internal/repository/sqlite"
	"os"
)

func main() {
	path := os.Getenv("DATABASE_PATH")
	if path == "" {
		path = "var/libseat.db"
	}
	var target string
	flag.StringVar(&path, "db", path, "source SQLite path")
	flag.StringVar(&target, "output", "", "new snapshot file (must not exist)")
	flag.Parse()
	if target == "" {
		fmt.Fprintln(os.Stderr, "--output is required")
		os.Exit(1)
	}
	db, e := sqlite.Open(path)
	if e != nil {
		fmt.Fprintln(os.Stderr, "cannot open database")
		os.Exit(1)
	}
	defer db.Close()
	if e = db.Backup(context.Background(), target); e != nil {
		fmt.Fprintln(os.Stderr, "backup failed:", e)
		os.Exit(1)
	}
	fmt.Println("consistent SQLite snapshot created; back up encryption keys separately")
}
