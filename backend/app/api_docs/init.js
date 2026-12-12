const options = {
  dom_id: "#swagger-ui",
  url: "/docs/openapi.yaml",
  presets: [SwaggerUIBundle.presets.apis],
  layout: "BaseLayout",
  deepLinking: true,
  supportedSubmitMethods: [],
  validatorUrl: null,
  queryConfigEnabled: false,
  persistAuthorization: false,
};
const contract = new URLSearchParams(location.search).get("contract");
if (contract === "nutrition") {
  options.url = "/docs/nutrition.yaml";
} else if (contract === "templates") {
  options.url = "/docs/templates.yaml";
}
SwaggerUIBundle(options);
