# Lakera Guard project id. The injection scanner's L2 layer
# (injection_scanner/lakera.py) sends it as project_id with every /v2/guard
# call, so the tuned project policy applies instead of the account default. A
# policy pointer, not a secret: the agenix LAKERA_API_KEY grants access.
{
  lakeraProjectId = "project-5833252261";
}
