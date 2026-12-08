// Files Home stage: search bar aligned to the right-sidebar root header, quick actions, and Recents.
import { memo, type RefObject } from "react";
import { FileIcon } from "../../file-icons";
import { DrivenList, DrivenRow } from "../../ui/DrivenList";
import { FileOutlineIcon, FilePlusIcon, FolderIcon, SearchIcon } from "./FilesIcons";
import { parentPath, type SearchHit } from "./store";
import { useFilesStrings } from "./filesStrings";

/** A search match in a list its search field drives (ui/DrivenList): the field keeps the keyboard and
 *  its arrows move `active`; a press or Return on the row picks it. */
export function SearchHitRow({
  hit,
  active,
  onPick,
}: {
  hit: SearchHit;
  active: boolean;
  onPick(hit: SearchHit): void;
}) {
  return (
    <DrivenRow
      kind="option"
      tabbable
      aria-selected={active}
      className={`fv-home-row${active ? " is-active" : ""}`}
      onPick={() => onPick(hit)}
    >
      <span className="fv-tree-ico">
        {hit.kind === "directory" ? <FolderIcon open={false} /> : <FileIcon path={hit.name} />}
      </span>
      <span className="fv-home-row-label">{hit.name}</span>
      {hit.folder ? <span className="fv-home-row-dir">{hit.folder}</span> : null}
    </DrivenRow>
  );
}

export const FilesHome = memo(function FilesHome({
  searchInputRef,
  searchQuery,
  searchIndex,
  searchHits,
  sidebarOpen,
  isRemote,
  recents,
  onSearchFocus,
  onSearchChange,
  onSearchKeyDown,
  onPickHit,
  onBrowseFiles,
  onNewFile,
  onChooseFolder,
  onOpenRecent,
}: {
  searchInputRef: RefObject<HTMLInputElement | null>;
  searchQuery: string;
  searchIndex: number;
  searchHits: readonly SearchHit[];
  sidebarOpen: boolean;
  isRemote?: boolean;
  recents: readonly string[];
  onSearchFocus(): void;
  onSearchChange(value: string): void;
  onSearchKeyDown(event: React.KeyboardEvent<HTMLInputElement>): void;
  onPickHit(hit: SearchHit): void;
  onBrowseFiles(): void;
  onNewFile(): void;
  onChooseFolder(): void;
  onOpenRecent(path: string): void;
}) {
  const strings = useFilesStrings();
  const trimmed = searchQuery.trim();

  return (
    <div className="fv-home">
      <div className="fv-home-inner">
        <label className="fv-search-box">
          <span className="fv-search-ico">
            <SearchIcon size={14} />
          </span>
          <input
            ref={searchInputRef}
            type="text"
            className="fv-search-input"
            placeholder={strings.t("files.search.placeholder")}
            value={searchQuery}
            onFocus={onSearchFocus}
            onChange={(event) => onSearchChange(event.target.value)}
            onKeyDown={onSearchKeyDown}
          />
        </label>

        {trimmed ? (
          <DrivenList kind="listbox" label={strings.t("files.search.resultsLabel")} className="fv-search-results">
            {searchHits.length === 0 ? (
              <div className="fv-search-empty">{strings.t("files.search.noResults")}</div>
            ) : (
              searchHits.map((hit, idx) => (
                <SearchHitRow key={hit.path} hit={hit} active={idx === searchIndex} onPick={onPickHit} />
              ))
            )}
          </DrivenList>
        ) : (
          <>
            <div className="fv-home-actions">
              {!sidebarOpen ? (
                <button type="button" className="fv-home-row" onClick={onBrowseFiles}>
                  <span className="fv-home-ico">
                    <FileOutlineIcon />
                  </span>
                  <span className="fv-home-row-label">{strings.t("files.home.browse")}</span>
                </button>
              ) : null}
              <button type="button" className="fv-home-row" onClick={onNewFile}>
                <span className="fv-home-ico">
                  <FilePlusIcon size={16} />
                </span>
                <span className="fv-home-row-label">{strings.t("files.action.newFile")}</span>
              </button>
              {!isRemote ? (
                <button type="button" className="fv-home-row" onClick={onChooseFolder}>
                  <span className="fv-home-ico">
                    <FolderIcon open={false} />
                  </span>
                  <span className="fv-home-row-label">{strings.t("files.action.openFolder")}</span>
                </button>
              ) : null}
            </div>

            {recents.length > 0 ? (
              <div className="fv-home-recents">
                <div className="fv-home-section">{strings.t("files.home.recents")}</div>
                {recents.map((path) => {
                  const name = path.slice(path.lastIndexOf("/") + 1);
                  const dir = parentPath(path);
                  return (
                    <button key={path} type="button" className="fv-home-row" onClick={() => onOpenRecent(path)}>
                      <span className="fv-tree-ico">
                        <FileIcon path={name} />
                      </span>
                      <span className="fv-home-row-label">{name}</span>
                      {dir ? <span className="fv-home-row-dir">{dir}</span> : null}
                    </button>
                  );
                })}
              </div>
            ) : null}
          </>
        )}
      </div>
    </div>
  );
});
