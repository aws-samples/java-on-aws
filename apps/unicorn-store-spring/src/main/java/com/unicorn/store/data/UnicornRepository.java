package com.unicorn.store.data;

import com.unicorn.store.model.Unicorn;
import org.springframework.data.repository.CrudRepository;

public interface UnicornRepository extends CrudRepository<Unicorn, String > {
}
