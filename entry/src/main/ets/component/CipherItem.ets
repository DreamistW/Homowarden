import {
  Cipher, CipherCopyField, CipherDisplayNameKind, CipherDisplaySubtitleKind
} from '../model/CipherModels';
import { CipherItemType } from '../utils/Constants';
import { canDeleteCipher } from '../utils/VaultOrganizationRepository';

/** 为危险操作标记文字样式，供右键和更多菜单共用。 */
interface CipherMenuItem extends MenuElement {
  destructive?: boolean;
}

/** 密码库列表和详情共用相同的条目类型图标。 */
export function cipherTypeIcon(type: CipherItemType): Resource {
  switch (type) {
    case CipherItemType.LOGIN: return $r('app.media.icon_cipher_login');
    case CipherItemType.NOTE: return $r('app.media.icon_cipher_note');
    case CipherItemType.CARD: return $r('app.media.icon_cipher_card');
    case CipherItemType.IDENTITY: return $r('app.media.icon_cipher_identity');
    default: return $r('app.media.icon_cipher_unknown');
  }
}

@Component
export struct CipherItem {
  cipher: Cipher = {} as Cipher;
  @Prop isCurrentDetail: boolean = false;
  @Prop dense: boolean = false;
  // 悬停由整行管理，指针移到菜单或卡片边缘时保持同一底色。
  @State private hovered: boolean = false;
  onTap?: () => void;
  onCopyField?: (field: CipherCopyField) => void;
  onEdit?: () => void;
  onOpenUrl?: () => void;
  // 删除意图交由列表宿主处理，菜单本身不执行数据修改。
  onDelete?: () => void;

  @Builder
  CipherTypeIcon() {
    Stack() {
      Image(cipherTypeIcon(this.cipher.type))
        .width(22)
        .height(22)
        .objectFit(ImageFit.Contain)
    }
    .width(36)
    .height(36)
    .borderRadius(9)
    .backgroundColor($r('app.color.vault_icon_background'))
    .margin({ right: 12 })
    .accessibilityLevel('no')
  }

  private getDisplayName(): ResourceStr {
    if (this.cipher.displayNameKind === CipherDisplayNameKind.DECRYPTION_FAILED) {
      // 解密失败时不得把原始密文直接展示给用户
      return $r('app.string.vault_decryption_failed_name');
    }
    return this.cipher.name;
  }

  private getDisplaySubtitle(): ResourceStr {
    switch (this.cipher.displaySubtitleKind) {
      case CipherDisplaySubtitleKind.DECRYPTION_FAILED:
        return $r('app.string.vault_decryption_failed_subtitle');
      case CipherDisplaySubtitleKind.LOGIN:
        return $r('app.string.vault_type_login');
      case CipherDisplaySubtitleKind.NOTE:
        return $r('app.string.vault_type_note');
      case CipherDisplaySubtitleKind.CARD:
        return $r('app.string.vault_type_card');
      case CipherDisplaySubtitleKind.IDENTITY:
        return $r('app.string.vault_type_identity');
      case CipherDisplaySubtitleKind.UNKNOWN:
        return $r('app.string.vault_type_unknown');
      default:
        return this.cipher.subtitle ?? '';
    }
  }

  private getMenuItems(): CipherMenuItem[] {
    const items: CipherMenuItem[] = [];
    if (this.cipher.type === CipherItemType.LOGIN) {
      this.addCopyMenuItem(items, $r('app.string.vault_copy_username'), CipherCopyField.USERNAME);
      if (this.cipher.viewPassword !== false) {
        this.addCopyMenuItem(items, $r('app.string.vault_copy_password'), CipherCopyField.PASSWORD);
        if (this.cipher.hasTotp) {
          this.addCopyMenuItem(items, $r('app.string.vault_copy_totp'), CipherCopyField.TOTP);
        }
      }
    } else if (this.cipher.type === CipherItemType.CARD && this.cipher.viewPassword !== false) {
      this.addCopyMenuItem(items, $r('app.string.vault_copy_card_number'), CipherCopyField.CARD_NUMBER);
      this.addCopyMenuItem(items, $r('app.string.vault_copy_security_code'), CipherCopyField.SECURITY_CODE);
    } else if (this.cipher.type === CipherItemType.IDENTITY) {
      this.addCopyMenuItem(items, $r('app.string.vault_copy_username'), CipherCopyField.USERNAME);
      this.addCopyMenuItem(items, $r('app.string.vault_copy_email'), CipherCopyField.EMAIL);
      this.addCopyMenuItem(items, $r('app.string.vault_copy_phone'), CipherCopyField.PHONE);
      this.addCopyMenuItem(items, $r('app.string.vault_copy_address'), CipherCopyField.ADDRESS);
    }
    items.push({
      value: $r('app.string.common_view'),
      action: () => this.onTap?.()
    });
    if (this.cipher.edit && !this.cipher.deletedDate) {
      items.push({
        value: $r('app.string.common_edit'),
        action: () => this.onEdit?.()
      });
    }
    // 未配置 URL 的登录项不提供前往入口；旧调用缺少可用性信息时保持原有菜单。
    if (this.cipher.type === CipherItemType.LOGIN && this.cipher.hasUrl !== false) {
      items.push({
        value: $r('app.string.vault_menu_open_url'),
        action: () => this.onOpenUrl?.()
      });
    }
    if (canDeleteCipher(this.cipher)) {
      items.push({ value: $r('app.string.common_delete'), destructive: true, action: () => this.onDelete?.() });
    }
    return items;
  }

  /** 空字段不生成快捷复制项；旧调用缺少字段可用性信息时保持原有菜单。 */
  private addCopyMenuItem(items: MenuElement[], label: ResourceStr, field: CipherCopyField): void {
    if (this.cipher.copyFields && !this.cipher.copyFields.includes(field)) {
      return;
    }
    items.push({
      value: label,
      action: () => this.onCopyField?.(field)
    });
  }

  @Builder
  private ContextMenuBuilder() {
    Menu() {
      ForEach(this.getMenuItems(), (item: CipherMenuItem) => {
        MenuItem({ content: item.value })
          .contentFontColor(item.destructive ? $r('sys.color.warning') : $r('sys.color.font_primary'))
          .onClick(() => {
            item.action?.();
          })
      })
    }
  }

  build() {
    Row() {
      Button({ type: ButtonType.Normal }) {
        Row() {
          this.CipherTypeIcon()
          Column() {
            Text(this.getDisplayName())
              .fontSize(16)
              .fontColor($r('sys.color.font_primary'))
              .fontWeight(FontWeight.Medium)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })

            Text(this.getDisplaySubtitle())
              .fontSize(14)
              .fontColor($r('app.color.cipher_label_foreground'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .buttonStyle(ButtonStyleMode.TEXTUAL)
      .hoverEffect(HoverEffect.None)
      .backgroundColor(Color.Transparent)
      .padding({ left: 10, right: 4, top: this.dense ? 8 : 12, bottom: this.dense ? 8 : 12 })
      .constraintSize({ minHeight: this.dense ? 56 : 64 })
      .layoutWeight(1)
      .accessibilityGroup(true)
      .accessibilitySelected(this.isCurrentDetail)
      .onClick(() => {
        this.onTap?.();
      })

      Button() {
        Text('\u22ee')
          .fontSize(24)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.icon_primary'))
      }
      .type(ButtonType.Circle)
      .buttonStyle(ButtonStyleMode.TEXTUAL)
      .hoverEffect(HoverEffect.None)
      .width(44)
      .height(44)
      .padding(0)
      .accessibilityText($r('app.string.vault_item_menu'))
      .bindMenu(this.ContextMenuBuilder, {
        backgroundColor: $r('app.color.menu_background_color'),
        backgroundBlurStyle: BlurStyle.NONE
      })
    }
    .width('100%')
    .padding({ left: 4, right: 4 })
    .borderRadius(10)
    .borderWidth(1)
    .borderColor(this.isCurrentDetail ? $r('app.color.main_nav_selected') : Color.Transparent)
    .backgroundColor(this.isCurrentDetail ? $r('app.color.vault_selected_background') :
      this.hovered ? $r('app.color.translucent_button_background') : Color.Transparent)
    .onHover((hovered: boolean) => { this.hovered = hovered; })
    .margin({ bottom: 4 })
    .bindContextMenu(this.ContextMenuBuilder, ResponseType.RightClick, {
      backgroundColor: $r('app.color.menu_background_color'),
      backgroundBlurStyle: BlurStyle.NONE
    })
  }
}
