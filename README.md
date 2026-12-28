# gha-utils

GitHub Actions that the org's other repos share. Each file describes itself and its inputs.

- [`argocd-app-diff/action.yml`](argocd-app-diff/action.yml): comments on a pull request with what it changes in the live Argo CD apps
- [`cleanup-registry/action.yml`](cleanup-registry/action.yml): deletes the old versions of an image on ghcr.io
- [`.github/workflows/docker-buildx.yaml`](.github/workflows/docker-buildx.yaml): builds and pushes an image, as a reusable workflow
- [`.github/workflows/e2e.yaml`](.github/workflows/e2e.yaml): runs a product's E2E Suite against its Beta, as a reusable workflow

The other repos use them from `@main`, so a merge here takes effect in all of them at once.
