/**
 * Stand-ins for the functions with which Ente stores its own people. With an
 * index of the worker they read and write that instead, so the code which uses
 * them does not have to know.
 */

import { v4 as uuidv4 } from "uuid";
import { store } from ".";
import type { CGroupUserEntityData } from "../ml/people";
import * as native from "../user-entity";
import { deleteUserEntity as deleteNative } from "../user-entity/remote";
import { newPersonEdits, personEdits, removePersonEdits } from "./edits";

export const savedCGroups = async () =>
    store.people
        ? [...store.people.persons.values()]
        : await native.savedCGroups();

export const addUserEntity = async (
    type: "cgroup",
    data: Partial<CGroupUserEntityData> &
        Pick<CGroupUserEntityData, "assigned" | "isHidden">,
    masterKey: string,
) => {
    if (!store.people) return native.addUserEntity(type, data, masterKey);
    let id = "";
    await store.save((people) => {
        const [person, edits] = newPersonEdits(
            people,
            data,
            data.assigned[0]!.id,
            uuidv4,
        );
        id = person;
        return edits;
    });
    return id;
};

export const updateOrCreateUserEntities = async (
    type: "cgroup",
    cgroups: native.CGroup[],
    masterKey: string,
) =>
    store.people
        ? store.save((people) =>
              cgroups.flatMap(({ id, data }) => personEdits(people, id, data)),
          )
        : native.updateOrCreateUserEntities(type, cgroups, masterKey);

export const deleteUserEntity = (id: string) =>
    store.people
        ? store.save((people) => removePersonEdits(people, id))
        : deleteNative(id);
