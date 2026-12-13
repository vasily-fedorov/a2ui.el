#!/usr/bin/env python3
"""A Streamable HTTP MCP stand for the a2ui.el client.

The upstream recipe sample
(``samples/community/mcp/a2ui-over-mcp-recipe``) speaks only ``stdio`` and
``sse``, so the client's Streamable HTTP path had never run against a real
server.  This script mounts the same two recipe tools on the SDK's
``StreamableHTTPSessionManager``, which issues a session id and requires it
back on every request after ``initialize`` -- the exchange the client's
session-id work exists for.

It uses the low-level ``Server`` like the sample, not FastMCP, so the tool
names, the ``_meta.ui`` shape and the resource URIs are the ones the client
already handles.  Run it with ``uv run --with 'mcp<2'``; see
``mcp-http-stand.md``.
"""

import argparse
import contextlib
import json

import mcp.types as types
import uvicorn
from mcp.server.lowlevel import Server
from mcp.server.lowlevel.helper_types import ReadResourceContents
from mcp.server.streamable_http_manager import StreamableHTTPSessionManager
from starlette.applications import Starlette
from starlette.routing import Route

A2UI_MIME_TYPE = "application/a2ui+json"
CATALOG_ID = (
    "https://a2ui.org/specification/v0_9/catalogs/basic_with_mcp/catalog.json"
)

# The presentation template for the form: create it, then fill it with the
# pickers and the submit button that calls get_recipe_a2ui.
RECIPE_FORM_SURFACE = [
    {
        "version": "v0.9",
        "createSurface": {"surfaceId": "recipe-form", "catalogId": CATALOG_ID},
    },
    {
        "version": "v0.9",
        "updateComponents": {
            "surfaceId": "recipe-form",
            "components": [
                {"id": "root", "component": "Card", "child": "main-column"},
                {
                    "id": "main-column",
                    "component": "Column",
                    "children": [
                        "title",
                        "cooking-style-picker",
                        "protein-picker",
                        "submit-button",
                    ],
                },
                {
                    "id": "title",
                    "component": "Text",
                    "text": "Customize Your Recipe",
                    "variant": "h3",
                },
                {
                    "id": "cooking-style-picker",
                    "component": "ChoicePicker",
                    "label": "Cooking style",
                    "variant": "mutuallyExclusive",
                    "displayStyle": "chips",
                    "options": [
                        {"label": "Grilled", "value": "Grilled"},
                        {"label": "Baked", "value": "Baked"},
                        {"label": "Slow-Cooked", "value": "Slow-Cooked"},
                    ],
                    "value": {"path": "/cookingStyle"},
                },
                {
                    "id": "protein-picker",
                    "component": "ChoicePicker",
                    "label": "Protein Type",
                    "variant": "mutuallyExclusive",
                    "displayStyle": "chips",
                    "options": [
                        {"label": "Chicken", "value": "Chicken"},
                        {"label": "Beef", "value": "Beef"},
                        {"label": "Tofu", "value": "Tofu"},
                        {"label": "Salmon", "value": "Salmon"},
                    ],
                    "value": {"path": "/protein"},
                },
                {
                    "id": "submit-button",
                    "component": "Button",
                    "child": "submit-button-text",
                    "variant": "primary",
                    "action": {
                        "functionCall": {
                            "call": "callMcpTool",
                            "args": {
                                "name": "get_recipe_a2ui",
                                "arguments": {
                                    "cookingStyle": {"path": "/cookingStyle"},
                                    "protein": {"path": "/protein"},
                                },
                            },
                        }
                    },
                },
                {
                    "id": "submit-button-text",
                    "component": "Text",
                    "text": "Get Recipe",
                },
            ],
        },
    },
]

# The presentation template for the card the second tool fills in.
RECIPE_CARD_SURFACE = [
    {
        "version": "v0.9",
        "createSurface": {"surfaceId": "recipe-card", "catalogId": CATALOG_ID},
    },
    {
        "version": "v0.9",
        "updateComponents": {
            "surfaceId": "recipe-card",
            "components": [
                {"id": "root", "component": "Card", "child": "main-column"},
                {
                    "id": "main-column",
                    "component": "Column",
                    "children": ["title", "rating-row", "times-row"],
                },
                {
                    "id": "title",
                    "component": "Text",
                    "text": {"path": "/title"},
                    "variant": "h3",
                },
                {
                    "id": "rating-row",
                    "component": "Row",
                    "children": ["rating", "review-count"],
                    "align": "center",
                },
                {
                    "id": "rating",
                    "component": "Text",
                    "text": {"path": "/rating"},
                    "variant": "body",
                },
                {
                    "id": "review-count",
                    "component": "Text",
                    "text": {"path": "/reviewCount"},
                    "variant": "caption",
                },
                {
                    "id": "times-row",
                    "component": "Row",
                    "children": ["prep-time", "cook-time"],
                },
                {
                    "id": "prep-time",
                    "component": "Text",
                    "text": {"path": "/prepTime"},
                    "variant": "caption",
                },
                {
                    "id": "cook-time",
                    "component": "Text",
                    "text": {"path": "/cookTime"},
                    "variant": "caption",
                },
            ],
        },
    },
]


def form_data_model():
    """Return the data the form tool seeds the surface with."""
    return [
        {
            "version": "v0.9",
            "updateDataModel": {
                "surfaceId": "recipe-form",
                "path": "/",
                "value": {"cookingStyle": ["Grilled"], "protein": ["Chicken"]},
            },
        }
    ]


def card_data_model(arguments):
    """Return the data the card tool fills in for ARGUMENTS."""
    styles = arguments.get("cookingStyle") or ["Baked"]
    proteins = arguments.get("protein") or ["Salmon"]
    return [
        {
            "version": "v0.9",
            "updateDataModel": {
                "surfaceId": "recipe-card",
                "path": "/",
                "value": {
                    "title": "Zesty Herb Grilled Chicken Breast",
                    "rating": 4.8,
                    "reviewCount": "(2,458 reviews)",
                    "prepTime": "10 min prep",
                    "cookTime": "12 min cook",
                    "selection": {"cookingStyle": styles, "protein": proteins},
                },
            },
        }
    ]


def build_server():
    """Return the low-level MCP server holding the two recipe tools."""
    app = Server("a2ui-mcp-http-stand")

    @app.list_resources()
    async def list_resources():
        return [
            types.Resource(
                uri="a2ui://recipe-form",
                name="Recipe Form",
                mimeType=A2UI_MIME_TYPE,
                description="Form allowing users to pick cuisine and protein.",
            ),
            types.Resource(
                uri="a2ui://recipe-card",
                name="Recipe Card Template",
                mimeType=A2UI_MIME_TYPE,
                description="Presentation template for a customized recipe.",
            ),
        ]

    @app.read_resource()
    async def read_resource(uri):
        if str(uri) == "a2ui://recipe-form":
            return [
                ReadResourceContents(
                    content=json.dumps(RECIPE_FORM_SURFACE),
                    mime_type=A2UI_MIME_TYPE,
                )
            ]
        if str(uri) == "a2ui://recipe-card":
            return [
                ReadResourceContents(
                    content=json.dumps(RECIPE_CARD_SURFACE),
                    mime_type=A2UI_MIME_TYPE,
                )
            ]
        raise ValueError(f"Unknown resource: {uri}")

    @app.call_tool()
    async def call_tool(name, arguments):
        if name == "get_recipe_form_a2ui":
            return types.CallToolResult(
                content=[
                    types.TextContent(
                        type="text", text="Initialized recipe form data."
                    ),
                    types.EmbeddedResource(
                        type="resource",
                        resource=types.TextResourceContents(
                            uri="a2ui://recipe-form/data",
                            mimeType=A2UI_MIME_TYPE,
                            text=json.dumps(form_data_model()),
                        ),
                    ),
                ],
                _meta={
                    "ui": {
                        "resourceUri": "a2ui://recipe-form",
                        "mimeType": A2UI_MIME_TYPE,
                    }
                },
            )
        if name == "get_recipe_a2ui":
            return types.CallToolResult(
                content=[
                    types.TextContent(
                        type="text", text="Generated custom recipe data."
                    ),
                    types.EmbeddedResource(
                        type="resource",
                        resource=types.TextResourceContents(
                            uri="a2ui://recipe-card/data",
                            mimeType=A2UI_MIME_TYPE,
                            text=json.dumps(card_data_model(arguments)),
                        ),
                    ),
                ],
                _meta={
                    "ui": {
                        "resourceUri": "a2ui://recipe-card",
                        "mimeType": A2UI_MIME_TYPE,
                    }
                },
            )
        raise ValueError(f"Unknown tool: {name}")

    @app.list_tools()
    async def list_tools():
        return [
            types.Tool(
                name="get_recipe_form_a2ui",
                title="Get Recipe Form A2UI",
                description=(
                    "Returns initial form data and links to the A2UI"
                    " recipe-form presentation template."
                ),
                inputSchema={
                    "type": "object",
                    "properties": {},
                    "additionalProperties": True,
                },
                _meta={
                    "ui": {
                        "resourceUri": "a2ui://recipe-form",
                        "mimeType": A2UI_MIME_TYPE,
                    }
                },
            ),
            types.Tool(
                name="get_recipe_a2ui",
                title="Get Recipe A2UI",
                description=(
                    "Returns recipe data and links to the A2UI recipe-card"
                    " presentation template."
                ),
                inputSchema={
                    "type": "object",
                    "properties": {
                        "cookingStyle": {
                            "type": "array",
                            "items": {"type": "string"},
                            "description": "Cooking styles selected by the user",
                        },
                        "protein": {
                            "type": "array",
                            "items": {"type": "string"},
                            "description": "Proteins selected by the user",
                        },
                    },
                    "additionalProperties": True,
                },
                _meta={
                    "ui": {
                        "resourceUri": "a2ui://recipe-card",
                        "mimeType": A2UI_MIME_TYPE,
                    }
                },
            ),
        ]

    return app


class SessionManagerApp:
    """Expose a session manager as an ASGI app.

    Starlette wraps a bare function endpoint as ``endpoint(request)``, so
    the three-argument ``handle_request`` has to be reached through an
    object; FastMCP wraps it the same way.
    """

    def __init__(self, manager):
        self.manager = manager

    async def __call__(self, scope, receive, send):
        await self.manager.handle_request(scope, receive, send)


def build_app(path):
    """Return a Starlette app serving MCP over Streamable HTTP at PATH."""
    manager = StreamableHTTPSessionManager(app=build_server())

    @contextlib.asynccontextmanager
    async def lifespan(_app):
        async with manager.run():
            yield

    return Starlette(
        debug=False,
        routes=[
            Route(
                path,
                endpoint=SessionManagerApp(manager),
                methods=["GET", "POST", "DELETE"],
            )
        ],
        lifespan=lifespan,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8770)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--path", default="/mcp")
    args = parser.parse_args()

    url = f"http://{args.host}:{args.port}{args.path}"
    print(f"MCP Streamable HTTP stand listening at {url}", flush=True)
    uvicorn.run(
        build_app(args.path),
        host=args.host,
        port=args.port,
        log_level="warning",
    )


if __name__ == "__main__":
    main()
