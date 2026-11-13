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
	flag.StringVar(&path, "db", path, "SQLite database path")
	flag.Parse()
	db, e := sqlite.Open(path)
	if e != nil {
		fmt.Fprintln(os.Stderr, "cannot open database")
		os.Exit(1)
	}
	defer db.Close()
	if e = db.Migrate(context.Background()); e != nil {
		fmt.Fprintln(os.Stderr, e)
		os.Exit(1)
	}
	fmt.Println("migrations verified and applied")
}
