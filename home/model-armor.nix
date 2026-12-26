# Google Cloud Model Armor endpoint ids. The injection scanner's L2 panel
# (injection_scanner/modelarmor.py) builds its sanitizeUserPrompt URL from them
# and authenticates with the agenix key `model-armor-sa-key` (SA `pi-scanner`,
# roles/modelarmor.user only). Pointers, not secrets: they grant no access
# without that key.
{
  project = "jm-pi-scanner";
  location = "europe-west4";
  template = "pi-scanner";
}
