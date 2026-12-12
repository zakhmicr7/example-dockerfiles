package main

import (
	"os"
	"time"

	"github.com/joho/godotenv"
	"github.com/rs/zerolog"
	"github.com/rs/zerolog/log"
	"github.com/urfave/cli/v2"
)

func main() {
	// load .env if present (local development)
	_ = godotenv.Load()

	zerolog.TimeFieldFormat = zerolog.TimeFormatUnix
	log.Logger = log.Output(zerolog.ConsoleWriter{Out: os.Stderr, TimeFormat: time.RFC3339})

	app := &cli.App{
		Name:     "hsa-repo-scan-plugin",
		Usage:    "HSA Dockerfile Scanner — extracts base images and packages, ingests to HSA Core",
		Compiled: time.Now(),
		Commands: []*cli.Command{
			{
				Name:   "scan",
				Usage:  "parse Dockerfile and ingest metadata to HSA Core",
				Flags:  scanFlags(),
				Action: runScan,
			},
		},
		Action: func(c *cli.Context) error {
			log.Error().Msg("provide subcommand: scan")
			return nil
		},
	}

	if err := app.Run(os.Args); err != nil {
		log.Error().Err(err).Msg("plugin execution failed")
		os.Exit(1)
	}
}
