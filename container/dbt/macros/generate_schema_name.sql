{#- A model's `schema` config is the S3 Tables namespace, used as-is (not "<target>_<custom>").
    Models without one go to the target schema (marts). -#}
{% macro generate_schema_name(custom_schema_name, node) -%}
    {{ (custom_schema_name or target.schema) | trim }}
{%- endmacro %}
