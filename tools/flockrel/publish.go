package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/google/go-github/v93/github"
)

type publisher struct {
	client      *github.Client
	owner, repo string
	root        string
	wait        func(time.Duration)
}

func runPublish(args []string) error {
	if len(args) < 3 {
		return fmt.Errorf("usage: flockrel publish <package> <version> <asset-file> [<extra-file>...]")
	}
	token, owner, repo, err := publishCredentials()
	if err != nil {
		return err
	}
	client, err := github.NewClient(github.WithHTTPClient(httpClient), github.WithAuthToken(token))
	if err != nil {
		return err
	}
	p := publisher{client: client, owner: owner, repo: repo, root: ".", wait: time.Sleep}
	return p.publish(context.Background(), args)
}

func publishCredentials() (string, string, string, error) {
	token := os.Getenv("GH_TOKEN")
	if token == "" {
		token = os.Getenv("GITHUB_TOKEN")
	}
	repo := os.Getenv("GH_REPO")
	if repo == "" {
		repo = os.Getenv("GITHUB_REPOSITORY")
	}
	parts := strings.Split(repo, "/")
	if token == "" || len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return "", "", "", fmt.Errorf("GitHub token and owner/repository are required")
	}
	return token, parts[0], parts[1], nil
}

func (p *publisher) publish(ctx context.Context, args []string) error {
	pkg, version, binary := args[0], args[1], args[2]
	v, err := loadVersions(filepath.Join(p.root, "versions.json"))
	if err != nil {
		return err
	}
	config, settings, ok := v.configOf(pkg)
	if !ok {
		config = pkg
	}
	tag := pkg + "-" + version
	title := publishTitle(pkg, config) + " " + version
	rel, resp, err := p.client.Repositories.GetReleaseByTag(ctx, p.owner, p.repo, tag)
	if err != nil {
		if resp == nil || resp.StatusCode != http.StatusNotFound {
			return err
		}
		latest, body := "false", title+" for Flock. Packages are listed in the signed manifest."
		rel, _, err = p.client.Repositories.CreateRelease(ctx, p.owner, p.repo, github.CreateReleaseRequest{
			TagName: tag, Name: &title, Body: &body, MakeLatest: &latest,
		})
		if err != nil {
			rel, _, err = p.client.Repositories.GetReleaseByTag(ctx, p.owner, p.repo, tag)
			if err != nil {
				return err
			}
		}
	}
	states, err := p.assetStates(ctx, rel.ID)
	if err != nil {
		return err
	}
	if settings.PublishSource {
		ext := "tar.gz"
		if pkg == "postgres" {
			ext = "tar.bz2"
		}
		name := tag + "-source." + ext
		if state, found := states[name]; found {
			if state != "uploaded" {
				if err := p.waitAsset(ctx, rel.ID, tag, name); err != nil {
					return err
				}
			}
		} else {
			tmp, err := os.MkdirTemp("", "flockrel-source-")
			if err != nil {
				return err
			}
			defer os.RemoveAll(tmp)
			path := filepath.Join(tmp, name)
			dest := path
			if config != pkg {
				dest = filepath.Join(tmp, "src")
			}
			cmd := exec.CommandContext(ctx, "bash", filepath.Join(p.root, "packages", config, "source.sh"), version, dest)
			cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
			cmd.Env = os.Environ()
			if config != pkg {
				cmd.Stdout = nil
				for key, value := range settings.Env {
					cmd.Env = append(cmd.Env, key+"="+value)
				}
			}
			if err := cmd.Run(); err != nil {
				return err
			}
			if config != pkg {
				tar := exec.CommandContext(ctx, "tar", "-C", tmp, "--exclude", ".git", "-czf", path, "src")
				tar.Stderr = os.Stderr
				if err := tar.Run(); err != nil {
					return err
				}
			}
			if err := p.uploadShared(ctx, rel.ID, tag, path); err != nil {
				return err
			}
			states[name] = "uploaded"
		}
	}
	for _, path := range args[3:] {
		info, err := os.Stat(path)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			continue
		}
		name := filepath.Base(path)
		if state, found := states[name]; found {
			if state != "uploaded" {
				if err := p.waitAsset(ctx, rel.ID, tag, name); err != nil {
					return err
				}
				states[name] = "uploaded"
			}
			continue
		}
		if err := p.uploadShared(ctx, rel.ID, tag, path); err != nil {
			return err
		}
		states[name] = "uploaded"
	}
	if err := p.upload(ctx, rel.ID, binary); err != nil {
		return err
	}
	fmt.Printf("published %s on %s\n", filepath.Base(binary), tag)
	return nil
}

func (p *publisher) assetStates(ctx context.Context, id int64) (map[string]string, error) {
	states := make(map[string]string)
	opts := &github.ListOptions{PerPage: 100}
	for {
		assets, resp, err := p.client.Repositories.ListReleaseAssets(ctx, p.owner, p.repo, id, opts)
		if err != nil {
			return nil, err
		}
		for _, a := range assets {
			states[a.GetName()] = a.GetState()
		}
		if resp.NextPage == 0 {
			return states, nil
		}
		opts.Page = resp.NextPage
	}
}

func (p *publisher) upload(ctx context.Context, id int64, path string) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	_, _, err = p.client.Repositories.UploadReleaseAsset(ctx, p.owner, p.repo, id, &github.UploadOptions{Name: filepath.Base(path)}, file)
	return err
}

func (p *publisher) uploadShared(ctx context.Context, id int64, tag, path string) error {
	if err := p.upload(ctx, id, path); err != nil {
		if waitErr := p.waitAsset(ctx, id, tag, filepath.Base(path)); waitErr != nil {
			return fmt.Errorf("upload %s: %v; %w", path, err, waitErr)
		}
	}
	return nil
}

func (p *publisher) waitAsset(ctx context.Context, id int64, tag, name string) error {
	for i := 0; i < 60; i++ {
		states, err := p.assetStates(ctx, id)
		if err != nil {
			return err
		}
		if states[name] == "uploaded" {
			return nil
		}
		p.wait(10 * time.Second)
	}
	return fmt.Errorf("%s is not uploaded on %s after 10 minutes", name, tag)
}

func publishTitle(pkg, config string) string {
	names := map[string]string{
		"postgres": "PostgreSQL", "mariadb": "MariaDB", "mysql": "MySQL", "mongodb": "MongoDB",
		"redis": "Redis", "valkey": "Valkey", "rabbitmq": "RabbitMQ", "meilisearch": "Meilisearch", "typesense": "Typesense",
		"rustfs": "RustFS", "bun": "Bun", "node": "Node.js", "php": "PHP", "php-exts": "PHP extensions",
		"rust": "Rust", "go": "Go", "laravel-cli": "Laravel CLI",
		"frankenphp": "FrankenPHP for PHP", "pgvector": "pgvector", "postgis": "PostGIS",
		"pgrouting": "pgRouting", "timescaledb": "TimescaleDB",
	}
	name := names[config]
	if name == "" {
		name = config
	}
	if config != pkg {
		return name + " for PostgreSQL " + extensionPackage.FindStringSubmatch(pkg)[2]
	}
	return name
}
