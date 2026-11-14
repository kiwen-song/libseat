package service

import (
	"database/sql"
	"errors"
)

func isSQLNoRows(err error) bool { return errors.Is(err, sql.ErrNoRows) }
