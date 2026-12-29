- **A deploy cut off halfway is finished by running it again**: `deploy.sh` registers
  the pipelines, and `morca-stack check` fails until they are. (#652)
- **The census's image is `ghcr.io/mojourney/census`**: `MORCA_IMAGE`'s default for
  deploy/hetzner follows it; versions before 1.48.1 are only at the old address. (#652)
