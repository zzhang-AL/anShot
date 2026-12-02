#!/usr/bin/env python3
"""
生成并签名 anShot 通用 iOS 快捷指令模板（无需 Apple 付费开发者证书）。

使用 macOS 自带 `/usr/bin/shortcuts sign --mode anyone` 生成 Apple 官方 AEA1 签名，
供 Linux 自部署服务器（无 macOS 签名工具）直接下发给 iPhone 一键安装。
首次安装时 iOS 快捷指令会弹出 1 个原生配置提问，粘贴引导页一键复制的 JSON 配置即可永久生效。
"""

import os
import plistlib
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

OBJ_CHAR = "\ufffc"
SYNCED_SENTINEL = "__ANSHOT_SYNCED__"
IMAGE_TYPE_PATTERN = "image|photo|图像|影像|圖片|照片|画像|png|jpeg|jpg|heic|heif|gif|webp|tiff|bmp"
WEB_PAGE_TYPE_PATTERN = r"safari|web\s*page|网页|網頁"


def make_token_string(parts):
    """构建 Apple Shortcuts 的 WFTextTokenString。
    parts 为元素列表：普通字符串，或 (output_uuid, output_name) 元组。
    """
    buf = []
    attachments = {}
    cursor = 0
    for part in parts:
        if isinstance(part, str):
            buf.append(part)
            cursor += len(part)
        else:
            out_uuid, out_name = part
            buf.append(OBJ_CHAR)
            attachments[f"{{{cursor}, 1}}"] = {
                "OutputName": out_name,
                "OutputUUID": out_uuid,
                "Type": "ActionOutput",
            }
            cursor += 1
    return {
        "Value": {
            "attachmentsByRange": attachments,
            "string": "".join(buf),
        },
        "WFSerializationType": "WFTextTokenString",
    }


def make_plain_token_string(text: str):
    return {
        "Value": {
            "attachmentsByRange": {},
            "string": text,
        },
        "WFSerializationType": "WFTextTokenString",
    }


def make_action_output_attachment(out_uuid: str, out_name: str, coerce_to_string: bool = False):
    value = {
        "OutputName": out_name,
        "OutputUUID": out_uuid,
        "Type": "ActionOutput",
    }
    if coerce_to_string:
        value["Aggrandizements"] = [
            {
                "Type": "WFCoercionVariableAggrandizement",
                "CoercionItemClass": "WFStringContentItem",
            }
        ]
    return {
        "Value": value,
        "WFSerializationType": "WFTextTokenAttachment",
    }


def make_extension_input_attachment():
    return {
        "Value": {
            "Type": "ExtensionInput",
        },
        "WFSerializationType": "WFTextTokenAttachment",
    }


def make_conditional_input(attachment):
    return {
        "Type": "Variable",
        "Variable": attachment,
    }


def make_dict_field(items):
    """items: [(key_str, value_token_string), ...]"""
    out_items = []
    for k, v in items:
        out_items.append({
            "WFItemType": 0,
            "WFKey": make_plain_token_string(k),
            "WFValue": v,
        })
    return {
        "Value": {
            "WFDictionaryFieldValueItems": out_items,
        },
        "WFSerializationType": "WFDictionaryFieldValue",
    }


def build_config_loader_actions():
    """构建 1 步导入问题 + JSON 词典解析动作，返回 (actions, import_questions, refs)。"""
    cfg_uuid = str(uuid.uuid4()).upper()
    dict_uuid = str(uuid.uuid4()).upper()
    url_uuid = str(uuid.uuid4()).upper()
    room_uuid = str(uuid.uuid4()).upper()
    token_uuid = str(uuid.uuid4()).upper()
    key_uuid = str(uuid.uuid4()).upper()

    actions = [
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.gettext",
            "WFWorkflowActionParameters": {
                "UUID": cfg_uuid,
                "WFTextActionText": '{"url":"","room":"","token":"","key":""}',
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.detect.dictionary",
            "WFWorkflowActionParameters": {
                "UUID": dict_uuid,
                "WFInput": make_action_output_attachment(cfg_uuid, "文本"),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
            "WFWorkflowActionParameters": {
                "UUID": url_uuid,
                "WFDictionaryKey": "url",
                "WFInput": make_action_output_attachment(dict_uuid, "词典"),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
            "WFWorkflowActionParameters": {
                "UUID": room_uuid,
                "WFDictionaryKey": "room",
                "WFInput": make_action_output_attachment(dict_uuid, "词典"),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
            "WFWorkflowActionParameters": {
                "UUID": token_uuid,
                "WFDictionaryKey": "token",
                "WFInput": make_action_output_attachment(dict_uuid, "词典"),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
            "WFWorkflowActionParameters": {
                "UUID": key_uuid,
                "WFDictionaryKey": "key",
                "WFInput": make_action_output_attachment(dict_uuid, "词典"),
            },
        },
    ]

    import_questions = [
        {
            "ActionIndex": 0,
            "Category": "Parameter",
            "DefaultValue": "",
            "ParameterKey": "WFTextActionText",
            "Text": "请粘贴扫码页上点击「复制配对配置」得到的内容（仅首次填写）",
        }
    ]

    refs = {
        "url": (url_uuid, "词典值"),
        "room": (room_uuid, "词典值"),
        "token": (token_uuid, "词典值"),
        "key": (key_uuid, "词典值"),
    }
    return actions, import_questions, refs


def make_single_action_token_string(out_uuid: str, out_name: str, coerce_class=None):
    att = {
        "OutputName": out_name,
        "OutputUUID": out_uuid,
        "Type": "ActionOutput",
    }
    if coerce_class:
        att["Aggrandizements"] = [
            {
                "Type": "WFCoercionVariableAggrandizement",
                "CoercionItemClass": coerce_class,
            }
        ]
    return {
        "Value": {
            "attachmentsByRange": {"{0, 1}": att},
            "string": OBJ_CHAR,
        },
        "WFSerializationType": "WFTextTokenString",
    }


def make_single_extension_token_string(coerce_class=None):
    att = {"Type": "ExtensionInput"}
    if coerce_class:
        att["Aggrandizements"] = [
            {
                "Type": "WFCoercionVariableAggrandizement",
                "CoercionItemClass": coerce_class,
            }
        ]
    return {
        "Value": {
            "attachmentsByRange": {"{0, 1}": att},
            "string": OBJ_CHAR,
        },
        "WFSerializationType": "WFTextTokenString",
    }


def make_json_text_dict(value_token_string):
    return {
        "Value": {
            "WFDictionaryFieldValueItems": [
                {
                    "WFItemType": 0,
                    "WFKey": make_plain_token_string("text"),
                    "WFValue": value_token_string,
                }
            ]
        },
        "WFSerializationType": "WFDictionaryFieldValue",
    }


def build_typed_post_actions(source_att, source_str_token, source_url_token, url_token, headers):
    """图片走 File 二进制，Safari 网页走 URL JSON，普通 URL/文本/空走纯文本 JSON，杜绝 Shortcuts 抓取网页 HTML。"""
    type_uuid = str(uuid.uuid4()).upper()
    match_img_uuid = str(uuid.uuid4()).upper()
    img_group_id = str(uuid.uuid4()).upper()
    img_req_uuid = str(uuid.uuid4()).upper()
    match_web_uuid = str(uuid.uuid4()).upper()
    web_group_id = str(uuid.uuid4()).upper()
    web_req_uuid = str(uuid.uuid4()).upper()
    text_req_uuid = str(uuid.uuid4()).upper()
    web_res_uuid = str(uuid.uuid4()).upper()
    final_res_uuid = str(uuid.uuid4()).upper()

    actions = [
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.getitemtype",
            "WFWorkflowActionParameters": {
                "UUID": type_uuid,
                "WFInput": source_att,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.text.match",
            "WFWorkflowActionParameters": {
                "UUID": match_img_uuid,
                "text": make_single_action_token_string(type_uuid, "类型"),
                "WFMatchTextPattern": IMAGE_TYPE_PATTERN,
                "WFMatchTextCaseSensitive": False,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": img_group_id,
                "WFControlFlowMode": 0,
                "WFCondition": 100,
                "WFInput": make_conditional_input(make_action_output_attachment(match_img_uuid, "匹配结果")),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": {
                "UUID": img_req_uuid,
                "WFURL": url_token,
                "WFHTTPMethod": "POST",
                "WFHTTPBodyType": "File",
                "WFRequestVariable": source_att,
                "ShowHeaders": True,
                "WFHTTPHeaders": headers,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": img_group_id,
                "WFControlFlowMode": 1,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.text.match",
            "WFWorkflowActionParameters": {
                "UUID": match_web_uuid,
                "text": make_single_action_token_string(type_uuid, "类型"),
                "WFMatchTextPattern": WEB_PAGE_TYPE_PATTERN,
                "WFMatchTextCaseSensitive": False,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": web_group_id,
                "WFControlFlowMode": 0,
                "WFCondition": 100,
                "WFInput": make_conditional_input(make_action_output_attachment(match_web_uuid, "匹配结果")),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": {
                "UUID": web_req_uuid,
                "WFURL": url_token,
                "WFHTTPMethod": "POST",
                "WFHTTPBodyType": "JSON",
                "WFJSONValues": make_json_text_dict(source_url_token),
                "ShowHeaders": True,
                "WFHTTPHeaders": headers,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": web_group_id,
                "WFControlFlowMode": 1,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": {
                "UUID": text_req_uuid,
                "WFURL": url_token,
                "WFHTTPMethod": "POST",
                "WFHTTPBodyType": "JSON",
                "WFJSONValues": make_json_text_dict(source_str_token),
                "ShowHeaders": True,
                "WFHTTPHeaders": headers,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": {
                "UUID": web_res_uuid,
                "GroupingIdentifier": web_group_id,
                "WFControlFlowMode": 2,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": {
                "UUID": final_res_uuid,
                "GroupingIdentifier": img_group_id,
                "WFControlFlowMode": 2,
            },
        },
    ]
    return actions, final_res_uuid


def build_push_actions(refs):
    clip_uuid = str(uuid.uuid4()).upper()
    headers = make_dict_field([
        ("Authorization", make_token_string(["Bearer ", refs["token"]])),
        ("X-Access-Key", make_token_string([refs["key"]])),
        ("X-Device-Name", make_plain_token_string("iPhone")),
        ("X-Platform", make_plain_token_string("ios")),
    ])
    url_token = make_token_string([
        refs["url"],
        "/api/v1/shortcuts/push?room=",
        refs["room"],
        "&device=iPhone&platform=ios",
    ])
    post_actions, _ = build_typed_post_actions(
        make_action_output_attachment(clip_uuid, "剪贴板"),
        make_single_action_token_string(clip_uuid, "剪贴板", "WFStringContentItem"),
        make_single_action_token_string(clip_uuid, "剪贴板", "WFURLContentItem"),
        url_token,
        headers,
    )
    return (
        [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.getclipboard",
                "WFWorkflowActionParameters": {
                    "UUID": clip_uuid,
                },
            }
        ]
        + post_actions
        + [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
                "WFWorkflowActionParameters": {
                    "WFNotificationActionTitle": "anShot 已发送到 Mac",
                    "WFNotificationActionBody": "在 Mac 上直接 ⌘V 粘贴即可",
                },
            }
        ]
    )


def build_pull_actions(refs):
    req_uuid = str(uuid.uuid4()).upper()
    return [
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
            "WFWorkflowActionParameters": {
                "UUID": req_uuid,
                "WFURL": make_token_string([
                    refs["url"],
                    "/api/v1/shortcuts/latest?room=",
                    refs["room"],
                ]),
                "WFHTTPMethod": "GET",
                "ShowHeaders": True,
                "WFHTTPHeaders": make_dict_field([
                    ("Authorization", make_token_string(["Bearer ", refs["token"]])),
                    ("X-Access-Key", make_token_string([refs["key"]])),
                ]),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.setclipboard",
            "WFWorkflowActionParameters": {
                "WFInput": make_action_output_attachment(req_uuid, "URL 的内容"),
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
            "WFWorkflowActionParameters": {
                "WFNotificationActionTitle": "anShot 已同步到 iPhone 剪贴板",
                "WFNotificationActionBody": "现在可直接粘贴 Mac 最新内容",
            },
        },
    ]


def build_smart_sync_actions(refs):
    share_group_id = str(uuid.uuid4()).upper()
    clip_uuid = str(uuid.uuid4()).upper()
    sentinel_group_id = str(uuid.uuid4()).upper()
    non_empty_group_id = str(uuid.uuid4()).upper()

    headers = make_dict_field([
        ("Authorization", make_token_string(["Bearer ", refs["token"]])),
        ("X-Access-Key", make_token_string([refs["key"]])),
        ("X-Device-Name", make_plain_token_string("iPhone")),
        ("X-Platform", make_plain_token_string("ios")),
    ])
    share_url = make_token_string([
        refs["url"],
        "/api/v1/shortcuts/sync?room=",
        refs["room"],
        "&force=push&device=iPhone&platform=ios",
    ])
    sync_url = make_token_string([
        refs["url"],
        "/api/v1/shortcuts/sync?room=",
        refs["room"],
        "&device=iPhone&platform=ios",
    ])

    share_actions, _ = build_typed_post_actions(
        make_extension_input_attachment(),
        make_single_extension_token_string("WFStringContentItem"),
        make_single_extension_token_string("WFURLContentItem"),
        share_url,
        headers,
    )
    clip_actions, clip_result_uuid = build_typed_post_actions(
        make_action_output_attachment(clip_uuid, "剪贴板"),
        make_single_action_token_string(clip_uuid, "剪贴板", "WFStringContentItem"),
        make_single_action_token_string(clip_uuid, "剪贴板", "WFURLContentItem"),
        sync_url,
        headers,
    )

    return (
        [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": share_group_id,
                    "WFControlFlowMode": 0,
                    "WFCondition": 100,
                    "WFInput": make_conditional_input(make_extension_input_attachment()),
                },
            }
        ]
        + share_actions
        + [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": share_group_id,
                    "WFControlFlowMode": 1,
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.getclipboard",
                "WFWorkflowActionParameters": {
                    "UUID": clip_uuid,
                },
            },
        ]
        + clip_actions
        + [
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": sentinel_group_id,
                    "WFControlFlowMode": 0,
                    "WFCondition": 4,
                    "WFConditionalActionString": SYNCED_SENTINEL,
                    "WFInput": make_conditional_input(
                        make_action_output_attachment(clip_result_uuid, "如果的结果", coerce_to_string=True)
                    ),
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": sentinel_group_id,
                    "WFControlFlowMode": 1,
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": non_empty_group_id,
                    "WFControlFlowMode": 0,
                    "WFCondition": 100,
                    "WFInput": make_conditional_input(
                        make_action_output_attachment(clip_result_uuid, "如果的结果")
                    ),
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.setclipboard",
                "WFWorkflowActionParameters": {
                    "WFInput": make_action_output_attachment(clip_result_uuid, "如果的结果"),
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": non_empty_group_id,
                    "WFControlFlowMode": 2,
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": sentinel_group_id,
                    "WFControlFlowMode": 2,
                },
            },
            {
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": {
                    "GroupingIdentifier": share_group_id,
                    "WFControlFlowMode": 2,
                },
            },
        ]
    )


def wrap_workflow(actions, import_questions, icon_color: int, icon_glyph: int, has_input_vars: bool = False):
    return {
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowClientVersion": "2605.0.5",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": has_input_vars,
        "WFWorkflowIcon": {
            "WFWorkflowIconStartColor": icon_color,
            "WFWorkflowIconGlyphNumber": icon_glyph,
        },
        "WFWorkflowImportQuestions": import_questions,
        "WFWorkflowInputContentItemClasses": [
            "WFStringContentItem",
            "WFImageContentItem",
            "WFURLContentItem",
            "WFGenericFileContentItem",
        ],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": ["NCWidget", "ActionExtension"],
        "WFWorkflowActions": actions,
    }


def build_shortcut_plist(kind: str):
    cfg_actions, import_questions, refs = build_config_loader_actions()
    if kind == "push":
        return wrap_workflow(cfg_actions + build_push_actions(refs), import_questions, 4282601983, 59771)
    if kind == "pull":
        return wrap_workflow(cfg_actions + build_pull_actions(refs), import_questions, 4292093695, 59770)
    if kind == "sync":
        return wrap_workflow(cfg_actions + build_smart_sync_actions(refs), import_questions, 4282601983, 59746, has_input_vars=True)
    raise ValueError(f"unknown kind: {kind}")


def main():
    repo_root = Path(__file__).resolve().parent.parent
    out_dir = repo_root / "sync-server" / "web" / "shortcuts"
    out_dir.mkdir(parents=True, exist_ok=True)

    targets = [
        ("sync", "anShot-Sync.shortcut"),
        ("push", "anShot-Push.shortcut"),
        ("pull", "anShot-Pull.shortcut"),
    ]

    with tempfile.TemporaryDirectory() as tmp:
        for kind, filename in targets:
            wf = build_shortcut_plist(kind)
            raw_path = Path(tmp) / f"raw-{filename}"
            out_path = out_dir / filename
            with open(raw_path, "wb") as f:
                plistlib.dump(wf, f, fmt=plistlib.FMT_BINARY)
            subprocess.run(["plutil", "-lint", str(raw_path)], check=True)
            res = subprocess.run(
                ["/usr/bin/shortcuts", "sign", "--mode", "anyone", "--input", str(raw_path), "--output", str(out_path)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            if res.returncode != 0:
                print(f"签名失败 {filename}: {res.stderr}", file=sys.stderr)
                sys.exit(res.returncode)
            os.chmod(out_path, 0o644)
            magic = out_path.read_bytes()[:4]
            print(f"✅ 已生成官方签名快捷指令: {out_path} ({out_path.stat().st_size} bytes, magic={magic!r})")


if __name__ == "__main__":
    main()
