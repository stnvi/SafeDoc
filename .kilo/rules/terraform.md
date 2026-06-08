# TERRAFORM
- **Standards:** Canonical format (`terraform fmt`). Use underscores for names.
- **Security:** No hardcoded secrets. Use variables or Secret Managers.
- **Resources:** Use `count` or `for_each` for repetitive resources.
- **State:** Use Remote State with locking (S3/DynamoDB) if detected.
- **Variables:** Mandatory descriptions and types for all variables.
- **Best Practices:** Prefer Modules for reusable components. Output essential IDs/ARNs.